import Foundation

public struct DetectorSettings: Codable, Equatable {
    public var repetitionSimilarity: Double = 0.965
    public var sustainedVoiceSeconds: Double = 1.4
    public var pauseCandidateSeconds: Double = 0.8
    public init() {}
}
public protocol SpeechEventDetecting {
    var version: String { get }
    func detect(_ observations: [AudioObservation]) throws -> [SpeechEvent]
}
public struct AudioFeatureExtractor {
    public static let sampleRate = 16_000.0
    public static let hopSeconds = 0.02
    public init() {}
    /// Linear interpolation preserves wall-clock duration; the AVFoundation decoder performs anti-aliasing on input.
    public static func resample(_ samples: [Float], from: Double, to: Double = sampleRate) -> [Float] {
        guard from.isFinite, to.isFinite, from > 0, to > 0, !samples.isEmpty else { return [] }
        if from == to { return samples }
        let requested = (Double(samples.count) * to / from).rounded(.down)
        guard requested.isFinite, requested >= 0, requested <= 57_600_000 else { return [] }
        let count = Int(requested)
        return (0..<count).map { i in
            let p = Double(i) * from / to, a = min(Int(p), samples.count-1), b = min(a+1, samples.count-1)
            return samples[a] + Float(p - Double(a)) * (samples[b]-samples[a])
        }
    }
    public func extract(_ samples: [Float], sampleRate: Double = sampleRate, offset: Double = 0) -> [AudioObservation] {
        guard offset.isFinite, offset >= 0 else { return [] }
        let pcm = Self.resample(samples, from: sampleRate)
        let hop = 320, length = 640
        guard pcm.count >= length else { return [] }
        var result: [AudioObservation] = []
        for base in stride(from: 0, through: pcm.count-length, by: hop) {
            let x = Array(pcm[base..<base+length]).map(Double.init)
            guard x.allSatisfy(\.isFinite) else {
                result.append(AudioObservation(time:offset+Double(base)/Self.sampleRate,duration:Self.hopSeconds,db:-120,speech:false,usable:false,bands:Array(repeating:0,count:6)))
                continue
            }
            let mean = Math.mean(x), y = x.map { $0 - mean }
            let energy = y.reduce(0) { $0+$1*$1 } / Double(length)
            let db = max(-120, 10*log10(max(energy, 1e-12)))
            let clipping = Double(x.filter { abs($0) >= 0.995 }.count) / Double(length)
            var crossings = 0
            for i in 1..<length { if (y[i] >= 0) != (y[i-1] >= 0) { crossings += 1 } }
            var bands: [Double] = []
            for f in [250.0, 500, 1000, 2000, 3000, 4000] {
                let c = 2*cos(2 * .pi*f/Self.sampleRate)
                var a = 0.0, b = 0.0
                for i in 0..<length {
                    let v = y[i] * (0.5-0.5*cos(2 * .pi*Double(i)/Double(length-1))) + c*a-b
                    b = a; a = v
                }
                bands.append(log1p(max(0, a*a+b*b-c*a*b)*1000))
            }
            var best = 0.0, bestLag = 0
            if db > -60 && clipping < 0.05 {
                // Positive normalized autocorrelation; choose the first strong local peak to avoid subharmonics.
                var correlations: [(Int, Double)] = []
                for lag in stride(from: 40, through: 267, by: 2) {
                    var dot = 0.0, aa = 0.0, bb = 0.0
                    for i in 0..<length-lag { dot += y[i]*y[i+lag]; aa += y[i]*y[i]; bb += y[i+lag]*y[i+lag] }
                    correlations.append((lag, dot/sqrt(max(1e-16, aa*bb))))
                }
                if let maximum = correlations.map(\.1).max(), maximum > 0.6 {
                    for i in correlations.indices {
                        let value = correlations[i].1
                        let left = i == 0 || value >= correlations[i-1].1
                        let right = i == correlations.count-1 || value > correlations[i+1].1
                        if value >= maximum*0.95 && left && right { bestLag = correlations[i].0; best = value; break }
                    }
                }
            }
            let zcr = Double(crossings)/Double(length)
            let noiseLike = zcr > 0.35 && Math.sd(bands)/max(0.001,Math.mean(bands)) < 0.25 && db > -30
            result.append(AudioObservation(time: offset+Double(base)/Self.sampleRate, duration: Self.hopSeconds, db: db, clipping: clipping, zcr: Double(crossings)/Double(length), pitch: bestLag > 0 ? Self.sampleRate/Double(bestLag) : nil, periodicity: best, noiseLike: noiseLike, speech: false, usable: clipping < 0.03 && !noiseLike, bands: bands))
        }
        let levels = result.map(\.db).sorted()
        let floor = levels[levels.count/5]
        let threshold = max(-55, min(-38, floor+9))
        for i in result.indices { result[i].speech = result[i].db > threshold && result[i].usable }
        // Speech is energy/context based, not a voiced-only mask. Keep short unvoiced and low-energy gaps.
        let mask = result.map(\.speech)
        for i in result.indices where !mask[i] && result[i].db > -65 {
            let lo = max(0, i-5), hi = min(result.count-1, i+5)
            if mask[lo...i].contains(true) && mask[i...hi].contains(true) { result[i].speech = true }
        }
        return result
    }
}
public struct SpeechEventDetector: SpeechEventDetecting {
    public var version: String { String(format:"acoustic-1.1;r=%.3f;voice=%.1fs;pause=%.1fs",settings.repetitionSimilarity,settings.sustainedVoiceSeconds,settings.pauseCandidateSeconds) }
    public var settings: DetectorSettings
    public init(settings: DetectorSettings = .init()) { self.settings = settings }
    public func detect(_ a: [AudioObservation]) -> [SpeechEvent] {
        guard !a.isEmpty else { return [] }
        var events: [SpeechEvent] = []
        func runs(_ predicate: (AudioObservation) -> Bool) -> [[AudioObservation]] {
            var all: [[AudioObservation]] = [], run: [AudioObservation] = []
            for o in a {
                if predicate(o) && (run.last.map { o.time - $0.time < 0.05 } ?? true) { run.append(o) }
                else { if !run.isEmpty { all.append(run) }; run = predicate(o) ? [o] : [] }
            }
            if !run.isEmpty { all.append(run) }; return all
        }
        for run in runs({ $0.speech && $0.pitch != nil && $0.usable }) {
            let duration = run.last!.time+run.last!.duration-run[0].time
            let pitches = run.compactMap(\.pitch), variation = Math.sd(pitches)/max(1, Math.mean(pitches))
            if duration >= settings.sustainedVoiceSeconds && variation < 0.12 {
                events.append(SpeechEvent(start: run[0].time, end: run.last!.time+run.last!.duration, label: .prolongation, evidence: "Sustained periodic voice for \(String(format: "%.1f", duration)) s; singing and ordinary emphasis can also trigger this.", score: Math.mean(run.map(\.periodicity))))
            }
        }
        for run in runs({ !$0.speech && $0.usable }) {
            let start = run[0].time, end = run.last!.time+run.last!.duration
            if end-start >= settings.pauseCandidateSeconds && a.contains(where: { $0.speech && $0.time < start && start-$0.time < 0.5 }) && a.contains(where: { $0.speech && $0.time >= end && $0.time-end < 0.5 }) {
                events.append(SpeechEvent(start: start, end: end, label: .pause, evidence: "Low-energy gap between speech regions. Acoustic silence cannot establish a block."))
            }
        }
        // Three consecutive matching 100–320 ms acoustic patterns. Compare spectral trajectories,
        // not amplitude alone; keep the low-energy boundaries and require changing spectra within a pattern.
        let strides = [5, 8, 12, 16]
        var i = 0
        while i+15 <= a.count {
            var found = false
            for n in strides where i+3*n <= a.count {
                let clip = Array(a[i..<i+3*n])
                guard clip.last!.time-clip.first!.time < Double(3*n)*0.025,
                      clip.filter(\.speech).count >= n*2, clip.allSatisfy(\.usable), clip.allSatisfy({ $0.bands.count == 6 }) else { continue }
                let first = Array(clip[0..<n])
                let spectralVariation = (0..<6).map { band in Math.sd(first.map { $0.bands[band] }) }.reduce(0,+)
                guard spectralVariation > 0.8 else { continue }
                var similarities: [Double] = []
                for repeatIndex in 1...2 {
                    var error = 0.0, magnitude = 0.0
                    for j in 0..<n { for b in 0..<6 {
                        let x = clip[j].bands[b], y = clip[j+repeatIndex*n].bands[b]
                        error += (x-y)*(x-y); magnitude += x*x+y*y
                    } }
                    similarities.append(1-error/max(0.001, magnitude))
                }
                let similarity = similarities.min() ?? 0
                if similarity >= settings.repetitionSimilarity {
                    events.append(SpeechEvent(start: clip[0].time, end: clip.last!.time+clip.last!.duration, label: .repetition, evidence: "Three similar short spectral trajectories; review whether this is speech repetition or another repeated sound.", score: similarity))
                    i += 3*n; found = true; break
                }
            }
            if !found { i += 2 }
        }
        return Self.merge(events).map { event in var e = event; e.detectorVersion = version; return e }
    }
    public static func merge(_ events: [SpeechEvent]) -> [SpeechEvent] {
        var output: [SpeechEvent] = []
        for label in EventLabel.allCases {
            for event in events.filter({ $0.label == label }).sorted(by: { $0.start < $1.start }) {
                if let idx = output.indices.last, output[idx].label == label, event.start <= output[idx].end+0.08 {
                    output[idx].end = max(output[idx].end, event.end)
                    output[idx].score = [output[idx].score, event.score].compactMap { $0 }.max()
                } else { output.append(event) }
            }
        }
        return output.sorted { $0.start < $1.start }
    }
}
public enum WindowAggregator {
    public static func windows(audio: [AudioObservation], faces: [FaceObservation], events: [SpeechEvent], duration: Double, camera: Bool, size: Double = 30) -> [FeatureWindow] {
        guard duration > 0, size > 0 else { return [] }
        return stride(from: 0.0, to: duration, by: size).map { summarize(audio: audio, faces: faces, events: events, start: $0, end: min(duration, $0+size), camera: camera) }
    }
    public static func summarize(audio: [AudioObservation], faces: [FaceObservation], events: [SpeechEvent], start: Double, end: Double, camera: Bool) -> FeatureWindow {
        let length = max(0, end-start)
        let a = audio.filter { $0.time < end && $0.time+$0.duration > start }
        func overlap(_ o: AudioObservation) -> Double { max(0, min(end, o.time+o.duration)-max(start, o.time)) }
        let usable = a.filter(\.usable), speech = usable.filter(\.speech)
        let coverage = min(length, usable.reduce(0) { $0+overlap($1) })
        let speechSeconds = min(length, speech.reduce(0) { $0+overlap($1) })
        var pauses: [Double] = [], run = 0.0, seenSpeech = false, previousEnd: Double?
        for o in a {
            if let previousEnd, o.time > previousEnd+0.01 { run = 0; seenSpeech = false }
            previousEnd = o.time+o.duration
            if o.usable && o.speech {
                if seenSpeech && run >= 0.15 { pauses.append(run) }; run = 0; seenSpeech = true
            } else if o.usable { run += overlap(o) } else { run = 0; seenSpeech = false }
        }
        let f = faces.filter { $0.time >= start && $0.time < end }
        let usableFaces = f.filter(\.usable)
        let faceCoverage = camera ? min(1, Double(usableFaces.count)*0.2/max(0.01, length)) : nil
        let clipping = Math.weighted(a.map { ($0.clipping, overlap($0)) }) ?? 0
        let quietLevels = a.map(\.db).sorted()
        var features: [String: Double] = [:]
        if !quietLevels.isEmpty {
            features["quietLevelDb"] = quietLevels[quietLevels.count/5]
            features["noiseLikeFraction"] = Math.weighted(a.map { ($0.noiseLike == true ? 1.0 : 0.0, overlap($0)) })
        }
        if coverage > 0 {
            features["speechFraction"] = speechSeconds/coverage
            features["pauseFraction"] = max(0, (coverage-speechSeconds)/coverage)
            features["levelDb"] = Math.weighted(usable.map { ($0.db, overlap($0)) })
            features["voicedFraction"] = speechSeconds > 0 ? speech.filter { $0.pitch != nil }.reduce(0) { $0+overlap($1) }/speechSeconds : nil
        }
        if speechSeconds >= 0.5 {
            features["pausesPerSpeechMinute"] = Double(pauses.count)*60/speechSeconds
            features["meanPauseSeconds"] = Math.mean(pauses)
        }
        let pitch = speech.compactMap(\.pitch)
        if pitch.count >= 10 {
            features["pitchHz"] = Math.mean(pitch); features["pitchCV"] = Math.sd(pitch)/max(1, Math.mean(pitch))
        }
        if let fc = faceCoverage, fc >= 0.5 {
            let mouths = usableFaces.compactMap(\.mouthOpening), eyes = usableFaces.compactMap(\.eyeOpening), motion = usableFaces.compactMap(\.headMotion)
            if !mouths.isEmpty { features["mouthOpening"] = Math.mean(mouths); features["mouthMovement"] = Math.sd(mouths) }
            if !eyes.isEmpty { features["eyeOpening"] = Math.mean(eyes) }
            if !motion.isEmpty { features["headMotion"] = Math.mean(motion) }
        }
        let inWindow = events.filter { $0.start >= start && $0.start < end }
        let candidates = inWindow.filter { $0.source != .manual }.count
        let confirmed = inWindow.filter { $0.state == .confirmed && $0.label != .pause && $0.label != .unsure }.count
        return FeatureWindow(start: start, end: end, features: features, speechSeconds: speechSeconds, audioCoverage: length > 0 ? coverage/length : 0, faceCoverage: faceCoverage, clippingFraction: clipping, candidateRate: speechSeconds > 0.5 ? Double(candidates)*60/speechSeconds : nil, reviewedRate: speechSeconds > 0.5 ? Double(confirmed)*60/speechSeconds : nil)
    }
}
