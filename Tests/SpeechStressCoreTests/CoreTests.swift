import XCTest
import CSQLite
@testable import SpeechStressCore

final class AudioTests: XCTestCase {
    func testResamplingKeepsDurationAndSamples() {
        let source = (0..<48000).map { Float($0)/48000 }
        let output = AudioFeatureExtractor.resample(source,from:48000)
        XCTAssertEqual(output.count,16000)
        XCTAssertEqual(output[8000],0.5,accuracy:0.0001)
        XCTAssertTrue(AudioFeatureExtractor.resample([],from:0).isEmpty)
    }
    func testSilenceHasNoInventedPitchEventsOrRates() {
        let observations = AudioFeatureExtractor().extract([Float](repeating:0,count:32000))
        XCTAssertFalse(observations.isEmpty)
        XCTAssertTrue(observations.allSatisfy { !$0.speech && $0.pitch == nil && $0.db <= -100 })
        XCTAssertTrue(SpeechEventDetector().detect(observations).isEmpty)
        let w = WindowAggregator.summarize(audio:observations,faces:[],events:[],start:0,end:2,camera:false)
        XCTAssertNil(w.candidateRate); XCTAssertNil(w.reviewedRate); XCTAssertNil(w.faceCoverage); XCTAssertNil(w.features["mouthOpening"])
    }
    func testRealWaveformPitchSustainedVoiceAndPause() {
        let pcm: [Float] = (0..<80000).map { i in
            let t = Double(i)/16000
            return (t >= 0.4 && t < 2.3) || (t >= 3.5 && t < 4.6) ? Float(0.3*sin(2 * .pi*200*t)) : 0
        }
        let a = AudioFeatureExtractor().extract(pcm)
        let pitch = a.filter { $0.time > 0.6 && $0.time < 2.1 }.compactMap(\.pitch)
        XCTAssertGreaterThan(pitch.count,30)
        XCTAssertEqual(Math.mean(pitch),200,accuracy:8)
        let events = SpeechEventDetector().detect(a)
        let sustained = events.filter { $0.label == .prolongation }
        XCTAssertFalse(sustained.isEmpty)
        XCTAssertLessThan(abs(sustained[0].start-0.4),0.1)
        XCTAssertTrue(events.contains { $0.label == .pause && $0.start > 2.1 && $0.end < 3.7 })
        XCTAssertFalse(events.contains { $0.label == .block })
        XCTAssertTrue(events.allSatisfy { $0.state == .unreviewed && $0.source == .acoustic })
    }
    func testRepeatedChirpWaveformProducesSpectralCandidate() {
        let period = 2560
        let pcm: [Float] = (0..<25600).map { i in
            if i >= period*5 { return 0 }
            let t = Double(i%period)/16000
            return Float(0.3*sin(2 * .pi*(200*t+2500*t*t)))
        }
        let a = AudioFeatureExtractor().extract(pcm)
        let events = SpeechEventDetector().detect(a)
        XCTAssertTrue(events.contains { $0.label == .repetition },"Repeated changing spectra should exercise the real baseline detector.")
    }
    func testLoudBroadbandNoiseIsFlaggedAsQualityIssue() {
        var state: UInt64 = 12345
        let pcm: [Float] = (0..<16000).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return Float(Double(state >> 32)/Double(UInt32.max)-0.5)*0.6
        }
        let observations = AudioFeatureExtractor().extract(pcm)
        XCTAssertGreaterThan(observations.filter { $0.noiseLike == true }.count,observations.count/3)
        XCTAssertTrue(observations.filter { $0.noiseLike == true }.allSatisfy { !$0.usable })
    }
    func testOverlapDeduplicationKeepsDistinctLabels() {
        let events = [SpeechEvent(start:1,end:2,label:.repetition,evidence:"a"),SpeechEvent(start:1.5,end:3,label:.repetition,evidence:"b"),SpeechEvent(start:1.6,end:2,label:.pause,evidence:"c"),SpeechEvent(start:5,end:6,label:.repetition,evidence:"d")]
        let merged = SpeechEventDetector.merge(events)
        XCTAssertEqual(merged.count,3)
        XCTAssertEqual(merged.first?.end,3)
    }
}
final class AlignmentTests: XCTestCase {
    func testObservationCrossingWindowBoundaryIsWeighted() {
        let a = [AudioObservation(time:29.99,duration:0.02,db:-20,speech:true)]
        let w = WindowAggregator.windows(audio:a,faces:[],events:[],duration:60,camera:false)
        XCTAssertEqual(w.count,2)
        XCTAssertEqual(w[0].speechSeconds,0.01,accuracy:0.000001)
        XCTAssertEqual(w[1].speechSeconds,0.01,accuracy:0.000001)
        XCTAssertEqual(w[1].audioCoverage,0.01/30,accuracy:0.000001)
    }
    func testRatesUseSpeakingTimeAndAnnotationCorrection() throws {
        var s = RecordingSession(title:"Synthetic rate fixture",hasCamera:false,microphoneID:"test")
        s.duration = 30
        s.audio = (0..<30).map { AudioObservation(time:Double($0),duration:1,db:-30,speech:$0<10) }
        var event = SpeechEvent(start:4,end:5,label:.repetition,evidence:"fixture"); event.state = .confirmed
        try s.upsertEvent(event)
        XCTAssertEqual(s.summary().reviewedRate!,6,accuracy:0.001)
        XCTAssertEqual(s.summary().candidateRate!,6,accuracy:0.001)
        event.state = .rejected; try s.upsertEvent(event)
        XCTAssertEqual(s.summary().reviewedRate!,0)
        XCTAssertEqual(s.summary().candidateRate!,6)
        event.state = .confirmed; event.label = .pause; try s.upsertEvent(event)
        XCTAssertEqual(s.summary().reviewedRate!,0)
    }
    func testRatingBoundsScopeAndNoDuplicateWholeSessionLabels() throws {
        var s = RecordingSession(title:"Synthetic ratings",hasCamera:false,microphoneID:"test"); s.duration = 100
        try s.upsertRating(StressRating(start:0,end:100,value:3,scope:.session))
        try s.upsertRating(StressRating(start:0,end:100,value:8,scope:.session))
        XCTAssertEqual(s.ratings.count,1); XCTAssertEqual(s.ratings[0].value,8)
        try s.upsertRating(StressRating(start:10,end:30,value:5,scope:.interval))
        XCTAssertThrowsError(try s.upsertRating(StressRating(start:25,end:45,value:5,scope:.interval)))
        XCTAssertThrowsError(try s.upsertRating(StressRating(start:95,end:110,value:5,scope:.interval)))
        let w = s.summary(start:10,end:30); XCTAssertEqual(w.start,10); XCTAssertEqual(w.end,30)
    }
    func testMissingAudioCameraAndBadQualityStayMissing() {
        let w = WindowAggregator.summarize(audio:[],faces:[],events:[],start:0,end:30,camera:true)
        XCTAssertEqual(w.audioCoverage,0); XCTAssertEqual(w.faceCoverage,0); XCTAssertTrue(w.features.isEmpty); XCTAssertNil(w.reviewedRate)
        let bad = [AudioObservation(time:0,duration:30,db:-1,clipping:0.5,speech:true,usable:false)]
        let b = WindowAggregator.summarize(audio:bad,faces:[],events:[],start:0,end:30,camera:false)
        XCTAssertEqual(b.audioCoverage,0); XCTAssertEqual(b.speechSeconds,0); XCTAssertEqual(b.clippingFraction,0.5)
    }
    func testWeightedAggregation() { XCTAssertEqual(Math.weighted([(2,10),(8,30)])!,6.5); XCTAssertNil(Math.weighted([(5,0)])) }
}

// Explicitly synthetic observations and targets. Never inserted into the application's personal history.
func syntheticSessions(count: Int = 16) -> [RecordingSession] {
    (0..<count).map { i in
        let value = 1.0+Double(i%7)
        var s = RecordingSession(title:"SYNTHETIC \(i)",hasCamera:false,microphoneID:"synthetic-microphone")
        s.createdAt = Date(timeIntervalSince1970:1_700_000_000+Double(i/2)*86400)
        s.duration = 60; s.status = .complete; s.analysisVersion = AppInfo.analysisVersion
        s.audio = (0..<60).map { j in
            let db: Double = j < 45 ? -40.0+value*3.0 : -65.0
            let pitch: Double? = j < 45 ? 150.0+value*15.0*sin(Double(j)) : nil
            return AudioObservation(time:Double(j),duration:1,db:db,pitch:pitch,speech:j<45)
        }
        s.ratings = [StressRating(start:0,end:60,value:value,scope:.session)]
        s.refreshSummaries(); return s
    }
}
final class ModelTests: XCTestCase {
    func testRidgeLifecycleHeldOutIsolationScalerAndSerialization() throws {
        let sessions = syntheticSessions()
        let outcome = try CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:sessions[0].captureConfiguration)
        let model = try XCTUnwrap(outcome.models.first)
        XCTAssertTrue(model.ready,model.reason)
        XCTAssertLessThan(model.evaluation.mae,model.evaluation.baselineMAE)
        XCTAssertTrue(Set(model.trainingIDs).isDisjoint(with:Set(model.heldOutIDs)))
        let trainSessions = sessions.filter { $0.createdAt < model.evaluation.cutoff }
        let testSessions = sessions.filter { $0.createdAt >= model.evaluation.cutoff }
        XCTAssertEqual(model.evaluation.trainCount,trainSessions.count)
        XCTAssertEqual(model.evaluation.testCount,testSessions.count)
        XCTAssertTrue(Set(trainSessions.map(\.id)).isDisjoint(with:Set(testSessions.map(\.id))))
        let index = model.featureNames.firstIndex(of:"levelDb")!
        XCTAssertEqual(model.means[index],Math.mean(trainSessions.map { $0.summary().features["levelDb"]! }),accuracy:1e-8)
        let encoder = JSONEncoder(); let decoded = try JSONDecoder().decode(PersonalModel.self,from:encoder.encode(model))
        XCTAssertEqual(model,decoded)
        let estimates = PersonalStressPredictor.estimates(session:sessions.last!,model:decoded)
        XCTAssertEqual(estimates.count,1); XCTAssertEqual(estimates[0].modelID,model.id); XCTAssertEqual(estimates[0].scope,.session)
        XCTAssertTrue((0...10).contains(estimates[0].value))
        var incompatible = sessions.last!; incompatible.microphoneID = "different"
        XCTAssertTrue(PersonalStressPredictor.estimates(session:incompatible,model:model).isEmpty)
        XCTAssertNil(model.predict([:]))
        XCTAssertEqual(outcome.models.count,1,"Missing camera must not become zero-valued camera training.")
    }
    func testWholeSessionTargetsAreNotExpandedIntoWindows() {
        var s = syntheticSessions()[0]; s.duration = 300
        let examples = CalibrationTrainer.examples([s],scope:.session,configuration:s.captureConfiguration)
        XCTAssertEqual(examples.count,0,"Insufficient matching coverage must not get a synthetic full-session target.")
        s.duration = 60
        XCTAssertEqual(CalibrationTrainer.examples([s],scope:.session,configuration:s.captureConfiguration).count,1)
        XCTAssertTrue(CalibrationTrainer.examples([s],scope:.interval,configuration:s.captureConfiguration).isEmpty)
    }
    func testInsufficientUniformAndUnpredictiveDataGateEstimates() throws {
        var sessions = syntheticSessions()
        let config = sessions[0].captureConfiguration
        XCTAssertTrue(try CalibrationTrainer.train(sessions:Array(sessions.prefix(3)),scope:.session,configuration:config).models.isEmpty)
        for i in sessions.indices { sessions[i].ratings[0].value = 5 }
        let constant = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:config).models.first)
        XCTAssertFalse(constant.ready); XCTAssertNil(constant.predict(sessions[0].summary().features))
        sessions = syntheticSessions()
        for i in 12..<sessions.count { sessions[i].ratings[0].value = 10-sessions[i].ratings[0].value }
        let bad = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:config).models.first)
        XCTAssertFalse(bad.ready)
    }
    func testRetrainingCreatesDistinctVersions() throws {
        let s = syntheticSessions()
        let a = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
        let b = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
        XCTAssertNotEqual(a.id,b.id); XCTAssertNotEqual(a.version,b.version)
        XCTAssertEqual(a.weights,b.weights)
    }
    func testIntervalTargetsUseTheirActualBoundsAndSeparateModel() throws {
        var sessions = syntheticSessions()
        for i in sessions.indices {
            sessions[i].ratings = [StressRating(start:5,end:35,value:sessions[i].ratings[0].value,scope:.interval)]
        }
        let examples = CalibrationTrainer.examples(sessions,scope:.interval,configuration:sessions[0].captureConfiguration)
        XCTAssertEqual(examples.count,16)
        XCTAssertTrue(examples.allSatisfy { $0.start == 5 && $0.end == 35 })
        XCTAssertTrue(CalibrationTrainer.examples(sessions,scope:.session,configuration:sessions[0].captureConfiguration).isEmpty)
        var rules = ReadinessRules(); rules.minimumLabelledSeconds = 300
        let model = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.interval,configuration:sessions[0].captureConfiguration,rules:rules).models.first)
        XCTAssertEqual(model.scope,.interval)
        let estimates = PersonalStressPredictor.estimates(session:sessions.last!,model:model)
        XCTAssertTrue(estimates.allSatisfy { $0.scope == .interval && $0.end-$0.start == 30 })
    }
    func testCameraComparisonUsesMatchedGroupsAndMissingFramesStayMissing() throws {
        var sessions = syntheticSessions()
        for i in sessions.indices {
            sessions[i].hasCamera = true; sessions[i].cameraID = "synthetic-camera"
            sessions[i].faces = (0..<300).map { frame in
                FaceObservation(time:Double(frame)*0.2,eyeOpening:0.2,mouthOpening:0.3+0.02*sin(Double(frame)),headMotion:0.1,quality:1,usable:true)
            }
            sessions[i].refreshSummaries()
        }
        let result = try CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:sessions[0].captureConfiguration)
        XCTAssertEqual(result.models.count,2)
        let camera = try XCTUnwrap(result.models.first { $0.featureNames.count == 7 })
        XCTAssertNotNil(camera.evaluation.pairedAudioMAE)
        XCTAssertTrue(Set(camera.trainingIDs).isDisjoint(with:Set(camera.heldOutIDs)))
        sessions[0].faces = []; sessions[0].refreshSummaries()
        XCTAssertNil(sessions[0].summary().features["headMotion"])
        XCTAssertNil(camera.predict(sessions[0].summary().features))
    }
    func testHeldOutValuesCannotChangeTrainingScalerOrWeights() throws {
        let original = syntheticSessions()
        let first = try XCTUnwrap(CalibrationTrainer.train(sessions:original,scope:.session,configuration:original[0].captureConfiguration).models.first)
        var changed = original
        for i in changed.indices where changed[i].createdAt >= first.evaluation.cutoff {
            changed[i].ratings[0].value = 10
            for j in changed[i].audio.indices { changed[i].audio[j].db += 50 }
        }
        let second = try XCTUnwrap(CalibrationTrainer.train(sessions:changed,scope:.session,configuration:changed[0].captureConfiguration).models.first)
        XCTAssertEqual(first.means,second.means); XCTAssertEqual(first.scales,second.scales)
        XCTAssertEqual(first.weights,second.weights); XCTAssertEqual(first.intercept,second.intercept)
        XCTAssertNotEqual(first.evaluation.mae,second.evaluation.mae)
    }
    func testGaussianSolveAndConstantFeatures() throws {
        let x = try CalibrationTrainer.solve([[4,1],[1,3]],[9,7])
        XCTAssertEqual(x[0],20.0/11,accuracy:1e-8); XCTAssertEqual(x[1],19.0/11,accuracy:1e-8)
    }
}
final class PersistenceTests: XCTestCase {
    func testRoundTripCorrectionsInvalidationDeletionAndVersionedEstimates() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        var sessions = syntheticSessions()
        let model = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:sessions[0].captureConfiguration).models.first)
        for s in sessions { try await store.save(s) }
        try await store.saveModels([model])
        let e = PersonalStressPredictor.estimates(session:sessions[15],model:model)
        try await store.appendEstimates(e); try await store.appendEstimates(e)
        let readEstimates = try await store.estimates(); XCTAssertEqual(readEstimates.count,1)
        let reopened = try RecordingStore(root:dir)
        let read = try await reopened.sessions(); XCTAssertEqual(read.count,16); XCTAssertEqual(read.last?.audio.count,60)
        sessions[0].ratings[0].value = 9
        try await store.save(sessions[0])
        let stale = try await store.models(); XCTAssertNotNil(stale.first?.invalidated)
        let historical = try await store.estimates(); XCTAssertEqual(historical.first?.modelID,model.id)
        try await store.deleteSession(sessions[0])
        let models = try await store.models(), estimates = try await store.estimates(), remaining = try await store.sessions()
        XCTAssertTrue(models.isEmpty); XCTAssertTrue(estimates.isEmpty); XCTAssertEqual(remaining.count,15)
        try await store.deleteAll(); let empty = try await store.sessions(); XCTAssertTrue(empty.isEmpty)
    }
    func testNewerSchemaIsRefusedWithoutErasingData() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        try await store.save(syntheticSessions()[0])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("speechstress.sqlite").path,&db),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db,"PRAGMA user_version=999",nil,nil,nil),SQLITE_OK)
        sqlite3_close(db)
        XCTAssertThrowsError(try RecordingStore(root:dir))
        let existing = try await store.sessions()
        XCTAssertEqual(existing.count,1)
    }
    func testInterruptedSessionRecoveryAndRetention() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        var s = RecordingSession(title:"Interrupted fixture",hasCamera:false,microphoneID:"test")
        s.mediaFile = "fixture.m4a"; s.createdAt = .distantPast
        try Data([1,2,3]).write(to:store.mediaURL(s)!)
        try await store.save(s); try await store.recoverInterrupted()
        let recovered = try await store.sessions(); XCTAssertEqual(recovered[0].status,.incomplete); XCTAssertNotNil(recovered[0].failure)
        try await store.applyRetention(days:7)
        let retained = try await store.sessions(); XCTAssertNil(retained[0].mediaFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath:dir.appendingPathComponent("Media/fixture.m4a").path))
    }
    func testArchiveUnitsProvenanceMissingValuesAndCSVQuoting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        var s = syntheticSessions()[0]
        s.notes = "Line 1\nLine 2"; s.tags = ["a,b"]
        s.events = [SpeechEvent(start:1,end:2,label:.unsure,evidence:"quote \"yes\", newline\n")]; s.refreshSummaries()
        try ExportService.export(sessions:[s],models:[],estimates:[],to:dir)
        let json = try JSONSerialization.jsonObject(with:Data(contentsOf:dir.appendingPathComponent("archive.json"))) as! [String:Any]
        XCTAssertEqual(json["schemaVersion"] as? Int,1)
        let events = try String(contentsOf:dir.appendingPathComponent("events.csv"),encoding:.utf8)
        XCTAssertTrue(events.contains("Acoustic candidate")); XCTAssertTrue(events.contains("\"\"yes\"\""))
        let windows = try String(contentsOf:dir.appendingPathComponent("windows.csv"),encoding:.utf8)
        XCTAssertTrue(windows.contains("\"\",\"0.0\""),"Missing face coverage is an empty CSV field.")
        XCTAssertEqual(ExportService.csv(["x,y","z\"a"]),"\"x,y\",\"z\"\"a\"")
    }
}
