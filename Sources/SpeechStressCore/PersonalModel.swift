import Foundation

public struct ReadinessRules: Codable, Equatable {
    public var minimumSessions = 8
    public var minimumLabelledSeconds: Double = 600
    public var minimumRatingSD: Double = 1
    public var minimumImprovement: Double = 0.1
    public var maximumMAE: Double = 2.5
    public init() {}
}
public struct TrainingExample: Codable, Equatable {
    public var sessionID: UUID
    public var ratingID: UUID
    public var date: Date
    public var start: Double
    public var end: Double
    public var value: Double
    public var features: [String: Double]
}
public struct ModelEvaluation: Codable, Equatable {
    public var mae: Double
    public var baselineMAE: Double
    public var trainMean: Double
    public var trainCount: Int
    public var testCount: Int
    public var trainingSessions: Int
    public var testSessions: Int
    public var cutoff: Date
    public var pairedAudioMAE: Double?
    public var labelledSeconds: Double
    public var ratingSD: Double
}
public struct PersonalModel: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var createdAt = Date()
    public var version: String
    public var scope: RatingScope
    public var configuration: String
    public var featureNames: [String]
    public var means: [Double]
    public var scales: [Double]
    public var weights: [Double]
    public var intercept: Double
    public var lambda: Double
    public var trainingIDs: [UUID]
    public var heldOutIDs: [UUID]
    public var sessionIDs: [UUID]
    public var evaluation: ModelEvaluation
    public var rules: ReadinessRules
    public var ready: Bool
    public var reason: String
    public var invalidated: String?
    public func predict(_ features: [String: Double]) -> Double? {
        guard ready, invalidated == nil, featureNames.count == weights.count else { return nil }
        return rawPrediction(features)
    }
    public func rawPrediction(_ features: [String: Double]) -> Double? {
        guard !featureNames.isEmpty, Set(featureNames).count == featureNames.count,
              featureNames.count == weights.count, means.count == weights.count, scales.count == weights.count,
              intercept.isFinite, weights.allSatisfy(\.isFinite), means.allSatisfy(\.isFinite),
              scales.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        var y = intercept
        for i in featureNames.indices {
            guard let x = features[featureNames[i]], x.isFinite else { return nil }
            y += weights[i]*(x-means[i])/scales[i]
        }
        return y.isFinite ? min(10, max(0, y)) : nil
    }
}
public struct StressEstimate: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var sessionID: UUID
    public var modelID: UUID
    public var modelVersion: String
    public var scope: RatingScope
    public var start: Double
    public var end: Double
    public var value: Double
    public var createdAt = Date()
}
public struct TrainingOutcome {
    public var models: [PersonalModel]
    public var message: String
}
public enum CalibrationTrainer {
    public static let audioFeatures = ["speechFraction", "pausesPerSpeechMinute", "meanPauseSeconds", "levelDb", "pitchCV"]
    public static let cameraFeatures = ["mouthMovement", "headMotion"]
    public static func examples(_ sessions: [RecordingSession], scope: RatingScope, configuration: String) -> [TrainingExample] {
        sessions.filter { $0.captureConfiguration == configuration && $0.status == .complete }.flatMap { s in
            s.ratings.filter { $0.scope == scope }.compactMap { r -> TrainingExample? in
                guard r.start >= 0, r.end <= s.duration+0.05, r.end > r.start, r.value.isFinite, (0...10).contains(r.value) else { return nil }
                if scope == .session && (abs(r.start) > 0.05 || abs(r.end-s.duration) > 0.05) { return nil }
                let w = s.summary(start: r.start, end: r.end)
                guard r.end-r.start >= 20, w.audioCoverage >= 0.8, w.speechSeconds >= 5, w.clippingFraction <= 0.02,
                      audioFeatures.allSatisfy({ w.features[$0]?.isFinite == true }) else { return nil }
                return TrainingExample(sessionID: s.id, ratingID: r.id, date: s.createdAt, start: r.start, end: r.end, value: r.value, features: w.features)
            }
        }
    }
    public static func train(sessions: [RecordingSession], scope: RatingScope, configuration: String, rules: ReadinessRules = .init()) throws -> TrainingOutcome {
        guard rules.minimumSessions >= 4, rules.minimumLabelledSeconds.isFinite, rules.minimumLabelledSeconds >= 0,
              rules.minimumRatingSD.isFinite, rules.minimumRatingSD >= 0, rules.minimumImprovement.isFinite,
              (0..<1).contains(rules.minimumImprovement), rules.maximumMAE.isFinite, rules.maximumMAE > 0 else {
            throw DataError.invalid("Readiness settings must contain finite, valid thresholds.")
        }
        let data = examples(sessions, scope: scope, configuration: configuration)
        let count = Set(data.map(\.sessionID)).count
        guard count >= max(4, rules.minimumSessions) else { return TrainingOutcome(models: [], message: "Still calibrating: \(count) usable independent sessions; need \(max(4, rules.minimumSessions)). Add ratings to recordings with at least 20 seconds and usable speech.") }
        let calendar = Calendar(identifier: .gregorian)
        var utc = calendar; utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let days = Set(data.map { utc.startOfDay(for: $0.date) }).sorted()
        guard days.count >= 3 else { return TrainingOutcome(models: [], message: "Still calibrating: record and rate on at least 3 separate UTC days for a later-day evaluation.") }
        let cutoff = days[min(days.count-1, max(1, Int(Double(days.count)*0.75)))]
        let train = data.filter { $0.date < cutoff }, test = data.filter { $0.date >= cutoff }
        guard Set(train.map(\.sessionID)).count >= 3, Set(test.map(\.sessionID)).count >= 2 else { return TrainingOutcome(models: [], message: "Still calibrating: need at least 3 earlier training sessions and 2 sessions on later held-out days.") }
        var models: [PersonalModel] = []
        let audio = try fit(train: train, test: test, features: audioFeatures, scope: scope, configuration: configuration, cutoff: cutoff, rules: rules)
        models.append(audio)
        let pairedTrain = train.filter { e in cameraFeatures.allSatisfy { e.features[$0] != nil } }
        let pairedTest = test.filter { e in cameraFeatures.allSatisfy { e.features[$0] != nil } }
        if Set(pairedTrain.map(\.sessionID)).count >= 3 && Set(pairedTest.map(\.sessionID)).count >= 2 && Set((pairedTrain+pairedTest).map(\.sessionID)).count >= rules.minimumSessions {
            var combined = try fit(train: pairedTrain, test: pairedTest, features: audioFeatures+cameraFeatures, scope: scope, configuration: configuration, cutoff: cutoff, rules: rules)
            // Matched labelled subset and split for a fair camera comparison.
            let matchedAudio = try fit(train: pairedTrain, test: pairedTest, features: audioFeatures, scope: scope, configuration: configuration, cutoff: cutoff, rules: rules)
            combined.evaluation.pairedAudioMAE = matchedAudio.evaluation.mae
            if combined.evaluation.mae >= matchedAudio.evaluation.mae {
                combined.ready = false; combined.reason = "Camera features did not improve on audio alone in the matched held-out sessions."
            }
            models.append(combined)
        }
        return TrainingOutcome(models: models, message: audio.reason)
    }
    private static func fit(train: [TrainingExample], test: [TrainingExample], features: [String], scope: RatingScope, configuration: String, cutoff: Date, rules: ReadinessRules) throws -> PersonalModel {
        let grouped = Dictionary(grouping: train, by: \.sessionID)
        func weightedMean(_ values: (TrainingExample) -> Double) -> Double {
            Math.weighted(train.map { (values($0), 1.0/Double(grouped[$0.sessionID]!.count)) })!
        }
        let means = features.map { f in weightedMean { $0.features[f]! } }
        let scales = features.enumerated().map { i, f in max(1e-8, sqrt(weightedMean { pow($0.features[f]!-means[i],2) })) }
        let yMean = weightedMean { $0.value }, n = features.count, lambda = 5.0
        var gram = Array(repeating: Array(repeating: 0.0, count: n), count: n), rhs = Array(repeating: 0.0, count: n)
        // Each independent session has equal total training weight, even with many interval labels.
        for row in train {
            let x = features.indices.map { (row.features[features[$0]]!-means[$0])/scales[$0] }
            let weight = 1.0/Double(grouped[row.sessionID]!.count)
            for i in 0..<n { rhs[i] += weight*x[i]*(row.value-yMean); for j in 0..<n { gram[i][j] += weight*x[i]*x[j] } }
        }
        for i in 0..<n { gram[i][i] += lambda }
        let weights = try solve(gram, rhs)
        let trainMean = Math.mean(grouped.values.map { Math.mean($0.map(\.value)) })
        var errors: [(Double,Double)] = [], baseErrors: [(Double,Double)] = []
        for row in test {
            let x = features.indices.map { (row.features[features[$0]]!-means[$0])/scales[$0] }
            let p = min(10,max(0,yMean+zip(x,weights).reduce(0) { $0+$1.0*$1.1 }))
            let seconds = row.end-row.start
            errors.append((abs(p-row.value),seconds)); baseErrors.append((abs(trainMean-row.value),seconds))
        }
        let all = train+test, seconds = all.reduce(0) { $0+$1.end-$1.start }, sd = Math.sd(all.map(\.value))
        let mae = Math.weighted(errors)!, baseline = Math.weighted(baseErrors)!
        // Readiness uses training-only variation/coverage; held-out labels only evaluate final performance.
        let trainSD = Math.sd(train.map(\.value)), trainSeconds = train.reduce(0) { $0+$1.end-$1.start }
        let enough = trainSeconds >= rules.minimumLabelledSeconds && trainSD >= rules.minimumRatingSD
        let improved = mae < baseline*(1-rules.minimumImprovement) && mae <= rules.maximumMAE
        let ready = enough && improved
        let reason: String
        if !enough { reason = "Still calibrating: earlier training labels need \(Int(rules.minimumLabelledSeconds)) seconds of usable coverage and rating SD ≥ \(rules.minimumRatingSD)." }
        else if !improved { reason = "Not yet predictive: held-out error has not improved enough over the training-mean baseline." }
        else { reason = "Ready for personal estimates on compatible recordings. Held-out MAE \(String(format: "%.2f",mae)) / 10; baseline \(String(format: "%.2f",baseline))." }
        return PersonalModel(version: "ridge-1.0-\(UUID().uuidString.prefix(8))", scope: scope, configuration: configuration, featureNames: features, means: means, scales: scales, weights: weights, intercept: yMean, lambda: lambda, trainingIDs: train.map(\.ratingID), heldOutIDs: test.map(\.ratingID), sessionIDs: Array(Set(all.map(\.sessionID))), evaluation: ModelEvaluation(mae: mae, baselineMAE: baseline, trainMean: trainMean, trainCount: train.count, testCount: test.count, trainingSessions: grouped.count, testSessions: Set(test.map(\.sessionID)).count, cutoff: cutoff, pairedAudioMAE: nil, labelledSeconds: seconds, ratingSD: sd), rules: rules, ready: ready, reason: reason)
    }
    public static func solve(_ a: [[Double]], _ b: [Double]) throws -> [Double] {
        var m = a, y = b; let n = b.count
        guard n > 0, a.count == n, a.allSatisfy({ $0.count == n && $0.allSatisfy(\.isFinite) }), b.allSatisfy(\.isFinite) else { throw DataError.invalid("Invalid regression matrix.") }
        for i in 0..<n {
            let pivot = (i..<n).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            if !m[pivot][i].isFinite || abs(m[pivot][i]) < 1e-12 { throw DataError.invalid("Regression matrix is singular or nonfinite.") }
            if pivot != i { m.swapAt(pivot,i); y.swapAt(pivot,i) }
            let v = m[i][i]; for j in i..<n { m[i][j] /= v }; y[i] /= v
            for k in 0..<n where k != i { let f = m[k][i]; for j in i..<n { m[k][j] -= f*m[i][j] }; y[k] -= f*y[i] }
        }
        guard y.allSatisfy(\.isFinite) else { throw DataError.invalid("Regression result is nonfinite.") }; return y
    }
}
public enum PersonalStressPredictor {
    public static func estimates(session: RecordingSession, model: PersonalModel) -> [StressEstimate] {
        guard model.configuration == session.captureConfiguration, model.ready, model.invalidated == nil, session.status == .complete else { return [] }
        let windows = model.scope == .session ? [session.summary()] : session.windows
        return windows.compactMap { w in
            guard w.end-w.start >= 20, w.audioCoverage >= 0.8, w.speechSeconds >= 5, w.clippingFraction <= 0.02, let p = model.predict(w.features) else { return nil }
            return StressEstimate(sessionID: session.id, modelID: model.id, modelVersion: model.version, scope: model.scope, start: w.start, end: w.end, value: p)
        }
    }
}
