import Foundation

public enum AppInfo {
    public static let schemaVersion = 1
    public static let analysisVersion = "acoustic-1.1/vision-1.0"
    public static let bundleID = "local.speechstress.mac"
}
public enum SessionStatus: String, Codable { case recording, complete, incomplete, analyzing, failed }
public enum EventLabel: String, Codable, CaseIterable, Identifiable {
    case pause = "Ordinary pause", repetition = "Repetition", prolongation = "Prolongation", block = "Possible block", unsure = "Unsure"
    public var id: String { rawValue }
}
public enum ReviewState: String, Codable, CaseIterable { case unreviewed, confirmed, rejected }
public enum EventSource: String, Codable { case acoustic = "Acoustic candidate", manual = "User added", learned = "Learned clip candidate" }
public enum RatingScope: String, Codable, CaseIterable { case session = "Whole session", interval = "Selected interval" }
public struct SpeechEvent: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var label: EventLabel
    public var state: ReviewState = .unreviewed
    public var source: EventSource = .acoustic
    public var detectorVersion = AppInfo.analysisVersion
    public var evidence: String
    public var score: Double? // Similarity/periodicity measure, never a probability.
    public var granularity: Double = 0.02
    public init(start: Double, end: Double, label: EventLabel, evidence: String, score: Double? = nil) {
        self.start = start; self.end = end; self.label = label; self.evidence = evidence; self.score = score
    }
}
public struct StressRating: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var value: Double
    public var scope: RatingScope
    public var updatedAt = Date()
    public init(start: Double, end: Double, value: Double, scope: RatingScope) {
        self.start = start; self.end = end; self.value = min(10, max(0, value)); self.scope = scope
    }
}
public struct AudioObservation: Codable, Equatable {
    public var time: Double
    public var duration: Double
    public var db: Double
    public var clipping: Double
    public var zcr: Double
    public var pitch: Double?
    public var periodicity: Double
    public var noiseLike: Bool?
    public var speech: Bool
    public var usable: Bool
    public var bands: [Double]
    public init(time: Double, duration: Double, db: Double, clipping: Double = 0, zcr: Double = 0, pitch: Double? = nil, periodicity: Double = 0, noiseLike: Bool = false, speech: Bool, usable: Bool = true, bands: [Double] = []) {
        self.time = time; self.duration = duration; self.db = db; self.clipping = clipping; self.zcr = zcr; self.pitch = pitch; self.periodicity = periodicity; self.noiseLike = noiseLike; self.speech = speech; self.usable = usable; self.bands = bands
    }
}
public struct FaceObservation: Codable, Equatable {
    public var time: Double
    public var eyeOpening: Double?
    public var mouthOpening: Double?
    public var headMotion: Double?
    public var quality: Double
    public var usable: Bool
    public init(time: Double, eyeOpening: Double?, mouthOpening: Double?, headMotion: Double?, quality: Double, usable: Bool) {
        self.time = time; self.eyeOpening = eyeOpening; self.mouthOpening = mouthOpening; self.headMotion = headMotion; self.quality = quality; self.usable = usable
    }
}
public struct FeatureWindow: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var features: [String: Double]
    public var speechSeconds: Double
    public var audioCoverage: Double
    public var faceCoverage: Double?
    public var clippingFraction: Double
    public var candidateRate: Double?
    public var reviewedRate: Double?
}
public struct RecordingSession: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var createdAt = Date()
    public var title: String
    public var tags: [String] = []
    public var notes = ""
    public var duration: Double = 0 { didSet { wholeSummary = nil } }
    public var mediaFile: String?
    public var hasCamera: Bool
    public var microphoneID: String
    public var cameraID: String?
    public var status: SessionStatus = .recording
    public var failure: String?
    public var analysisVersion: String?
    public var audio: [AudioObservation] = [] { didSet { wholeSummary = nil } }
    public var faces: [FaceObservation] = [] { didSet { wholeSummary = nil } }
    public var windows: [FeatureWindow] = []
    public var events: [SpeechEvent] = [] { didSet { wholeSummary = nil } }
    public private(set) var wholeSummary: FeatureWindow?
    public var ratings: [StressRating] = []
    public var captureConfiguration: String { "mic=\(microphoneID);camera=\(cameraID ?? "none");analysis=\(analysisVersion ?? AppInfo.analysisVersion)" }
    public init(title: String, hasCamera: Bool, microphoneID: String, cameraID: String? = nil) {
        self.title = title; self.hasCamera = hasCamera; self.microphoneID = microphoneID; self.cameraID = cameraID
    }
    public mutating func refreshSummaries() {
        windows = WindowAggregator.windows(audio: audio, faces: faces, events: events, duration: duration, camera: hasCamera)
        wholeSummary = WindowAggregator.summarize(audio:audio,faces:faces,events:events,start:0,end:duration,camera:hasCamera)
    }
    public func summary(start: Double = 0, end: Double? = nil) -> FeatureWindow {
        if start == 0, end == nil || abs((end ?? duration)-duration) < 1e-8, let wholeSummary { return wholeSummary }
        return WindowAggregator.summarize(audio: audio, faces: faces, events: events, start: start, end: end ?? duration, camera: hasCamera)
    }
    public mutating func upsertRating(_ rating: StressRating) throws {
        guard rating.start >= 0, rating.end <= duration + 0.05, rating.end > rating.start, rating.value.isFinite, (0...10).contains(rating.value) else { throw DataError.invalid("Rating interval must be inside the recording.") }
        if rating.scope == .session {
            guard abs(rating.start) < 0.05, abs(rating.end-duration) < 0.05 else { throw DataError.invalid("A whole-session rating must cover the full recording.") }
            ratings.removeAll { $0.scope == .session }
        } else if ratings.contains(where: { $0.id != rating.id && $0.scope == .interval && max($0.start, rating.start) < min($0.end, rating.end) }) {
            throw DataError.invalid("Interval ratings cannot overlap. Edit the existing rating or select a separate interval.")
        }
        ratings.removeAll { $0.id == rating.id }; ratings.append(rating)
    }
    public mutating func upsertEvent(_ event: SpeechEvent) throws {
        guard event.start >= 0, event.end <= duration + 0.05, event.end > event.start else { throw DataError.invalid("Event interval must be inside the recording.") }
        events.removeAll { $0.id == event.id }; events.append(event); events.sort { $0.start < $1.start }; refreshSummaries()
    }
}
public enum DataError: LocalizedError {
    case invalid(String), database(String), media(String)
    public var errorDescription: String? { switch self { case .invalid(let s), .database(let s), .media(let s): return s } }
}
public enum Math {
    public static func mean(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0,+) / Double(a.count) }
    public static func sd(_ a: [Double]) -> Double { let m = mean(a); return sqrt(mean(a.map { ($0-m)*($0-m) })) }
    public static func weighted(_ pairs: [(Double, Double)]) -> Double? {
        let valid = pairs.filter { $0.0.isFinite && $0.1.isFinite && $0.1 > 0 }
        let d = valid.reduce(0) { $0 + $1.1 }; return d > 0 ? valid.reduce(0) { $0 + $1.0*$1.1 } / d : nil
    }
}
