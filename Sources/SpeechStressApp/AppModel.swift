import SwiftUI
import AVFoundation
import SpeechStressCore

@MainActor
final class AppModel: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case record = "Record", sessions = "Sessions", trends = "Trends", calibration = "Calibration"
        var id: String { rawValue }
        var icon: String { switch self { case .record: return "mic.circle"; case .sessions: return "rectangle.stack"; case .trends: return "chart.xyaxis.line"; case .calibration: return "slider.horizontal.3" } }
    }
    @Published var page: Page? = .record
    @Published var sessions: [RecordingSession] = []
    @Published var models: [PersonalModel] = []
    @Published var estimates: [StressEstimate] = []
    @Published var selectedSessionID: UUID?
    @Published var busy: String?
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var notice: String?
    @Published var isReady = false
    @Published var settingsPresented = false
    let capture = CaptureService()
    let analyzer = SessionAnalyzer()
    let root: URL
    private(set) var store: RecordingStore?
    private var operationID: UUID?
    private var activeSession: RecordingSession?
    init(dataRoot: URL? = nil) {
        if let dataRoot { root = dataRoot }
        else if let override = ProcessInfo.processInfo.environment["SPEECHSTRESS_DATA_DIR"] {
            root = URL(fileURLWithPath:override,isDirectory:true)
        } else { root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("SpeechStress",isDirectory:true) }
        RecordingAppDelegate.capture = capture
        capture.onStarted = { [weak self] date in self?.activeSession?.createdAt = date }
        capture.onFinish = { [weak self] url,duration,reason in Task { await self?.recordingFinished(url:url,duration:duration,reason:reason) } }
        Task {
            do {
                let root = root
                let repository = try await Task.detached(priority:.userInitiated) { try RecordingStore(root:root) }.value
                store = repository; try await repository.recoverInterrupted()
                try await repository.applyRetention(days:UserDefaults.standard.integer(forKey:"retentionDays"))
                try await reload(); isReady = true
            } catch { self.error = error.localizedDescription }
        }
    }
    func reload() async throws {
        guard let store else { return }
        sessions = try await store.sessions(); models = try await store.models(); estimates = try await store.estimates()
    }
    var selected: RecordingSession? { sessions.first { $0.id == selectedSessionID } }
    var detectorSettings: DetectorSettings {
        var s = DetectorSettings()
        if let v = UserDefaults.standard.object(forKey:"similarity") as? Double { s.repetitionSimilarity = v }
        if let v = UserDefaults.standard.object(forKey:"sustained") as? Double { s.sustainedVoiceSeconds = v }
        if let v = UserDefaults.standard.object(forKey:"pauseThreshold") as? Double { s.pauseCandidateSeconds = v }
        return s
    }
    var readinessRules: ReadinessRules {
        var r = ReadinessRules()
        if let v = UserDefaults.standard.object(forKey:"minSessions") as? Int { r.minimumSessions = max(4,v) }
        if let v = UserDefaults.standard.object(forKey:"minSeconds") as? Double { r.minimumLabelledSeconds = max(120,v) }
        if let v = UserDefaults.standard.object(forKey:"minSD") as? Double { r.minimumRatingSD = max(0.25,v) }
        if let v = UserDefaults.standard.object(forKey:"improvement") as? Double { r.minimumImprovement = max(0.01,min(0.9,v)) }
        if let v = UserDefaults.standard.object(forKey:"maxMAE") as? Double { r.maximumMAE = max(0.1,v) }
        return r
    }
    func open(_ session: RecordingSession) { selectedSessionID = session.id; page = .sessions }
    func operate(_ message: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        busy = message; progress = 0
        let operation = operation
        let id = UUID(); operationID = id
        Task {
            defer { if operationID == id { busy = nil; progress = 0; operationID = nil } }
            do { try await operation() } catch { self.error = error.localizedDescription }
        }
    }
    func start(title: String, tags: String, microphone: String, camera: String?) {
        guard let store, isReady, !capture.isRecording else { return }
        operate("Preparing recording") {
            var s = RecordingSession(title:title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "Recording \(Date().formatted(date:.abbreviated,time:.shortened))" : title,hasCamera:camera != nil,microphoneID:microphone,cameraID:camera)
            s.tags = Self.tags(tags)
            s.mediaFile = s.id.uuidString+(camera == nil ? ".m4a" : ".mov")
            try await store.save(s); self.activeSession = s
            do {
                try await self.capture.start(microphoneID:microphone,cameraID:camera,to:store.mediaURL(s)!)
                try await self.reload(); self.notice = nil
            } catch {
                s.status = .failed; s.failure = error.localizedDescription
                try await store.save(s); self.activeSession = nil; try await self.reload(); throw error
            }
        }
    }
    func rateRecent(value: Double) {
        guard var session = activeSession, capture.elapsed >= 5, let store else { return }
        let end = capture.elapsed, start = max(0,end-30)
        var r = StressRating(start:start,end:end,value:value,scope:.interval)
        // Recent rating replaces the most recent overlapping live rating, rather than creating duplicate targets.
        if let previous = session.ratings.last(where: { $0.scope == .interval && $0.end > start }) { r.id = previous.id; r.start = previous.start }
        session.duration = end
        do { try session.upsertRating(r); activeSession = session
            let snapshot = session
            Task { do { try await store.save(snapshot) } catch { self.error = error.localizedDescription } }
            notice = "Saved reported stress \(Int(value))/10 for \(timeString(r.start))–\(timeString(r.end))."
        } catch { self.error = error.localizedDescription }
    }
    private func recordingFinished(url: URL, duration: Double, reason: String?) async {
        guard var session = activeSession, let store else { return }
        activeSession = nil; session.duration = duration; session.failure = reason
        session.status = reason == nil && duration > 0 ? .complete : .incomplete
        do {
            try await store.save(session); try await reload(); selectedSessionID = session.id; page = .sessions
            if RecordingAppDelegate.terminationHandler != nil {
                RecordingAppDelegate.terminationHandler?(); RecordingAppDelegate.terminationHandler = nil; return
            }
            if duration > 0 { analyze(session) }
        } catch { self.error = error.localizedDescription; RecordingAppDelegate.terminationHandler?(); RecordingAppDelegate.terminationHandler = nil }
    }
    func analyze(_ session: RecordingSession) {
        guard let store, let url = store.mediaURL(session) else { error = "Media is no longer available for analysis."; return }
        operate("Analyzing recording") {
            var pending = session; pending.status = .analyzing; try await store.save(pending); try await self.reload()
            do {
                let jobID = self.operationID
                let result = try await self.analyzer.analyze(session,url:url,settings:self.detectorSettings) { fraction,text in
                    Task { @MainActor in if self.operationID == jobID { self.progress = fraction; self.busy = text } }
                }
                try await store.save(result); try await self.reload()
                for model in self.latestModels(for:result) { try await store.appendEstimates(PersonalStressPredictor.estimates(session:result,model:model)) }
                try await self.reload(); self.notice = "Analysis saved. Review acoustic candidates and add a reported stress rating."
            } catch { pending.status = .failed; pending.failure = error.localizedDescription; try await store.save(pending); try await self.reload(); throw error }
        }
    }
    private func latestModels(for session: RecordingSession) -> [PersonalModel] {
        var scopes = Set<String>()
        return models.filter { m in
            guard m.ready, m.invalidated == nil, m.configuration == session.captureConfiguration else { return false }
            return scopes.insert(m.scope.rawValue).inserted
        }
    }
    func save(_ session: RecordingSession) {
        guard let store else { return }
        operate("Saving changes") { try await store.save(session); try await self.reload() }
    }
    func train(scope: RatingScope, configuration: String) {
        guard let store else { return }
        let source = sessions, rules = readinessRules
        operate("Training and evaluating personal models") {
            let outcome = try await Task.detached(priority:.userInitiated) { try CalibrationTrainer.train(sessions:source,scope:scope,configuration:configuration,rules:rules) }.value
            try await store.saveModels(outcome.models); try await self.reload(); self.notice = outcome.message
        }
    }
    func generateEstimates(model: PersonalModel) {
        guard let store else { return }
        let source = sessions
        operate("Saving versioned estimates") {
            let new = await Task.detached { source.flatMap { PersonalStressPredictor.estimates(session:$0,model:model) } }.value
            try await store.appendEstimates(new); try await self.reload(); self.notice = "Saved estimates for compatible, usable intervals. Historical model versions remain separate."
        }
    }
    func delete(_ session: RecordingSession) {
        guard let store else { return }
        operate("Deleting session and trained models") { try await store.deleteSession(session); if self.selectedSessionID == session.id { self.selectedSessionID = nil }; try await self.reload() }
    }
    func deleteAll() {
        guard let store else { return }
        operate("Deleting all personal data") { try await store.deleteAll(); self.selectedSessionID = nil; try await self.reload(); self.notice = "All sessions, media, models, and estimates were deleted." }
    }
    func deleteModels() {
        guard let store else { return }
        operate("Deleting models and estimates") { try await store.deleteModels(); try await self.reload() }
    }
    func applyRetention() {
        guard let store else { return }
        operate("Applying media retention") { try await store.applyRetention(days:UserDefaults.standard.integer(forKey:"retentionDays")); try await self.reload() }
    }
    func export(clips: Bool = false) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true; panel.prompt = "Export here"; panel.message = clips ? "Choose a folder for confirmed event WAV clips and their training manifest." : "Choose a folder for the JSON and CSV archive. Recordings are not copied."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let destination = directory.appendingPathComponent("SpeechStress-\(clips ? "clips" : "archive")-\(Int(Date().timeIntervalSince1970))",isDirectory:true)
        let source = sessions, models = models, estimates = estimates, root = root
        operate(clips ? "Exporting reviewed audio clips" : "Exporting archive") {
            if clips {
                let count = try await ReviewedClipExporter().export(sessions:source,root:root,to:destination)
                self.notice = "Exported \(count) confirmed clips. Ordinary pauses are included as a separate label; rejected and unsure events are excluded."
            } else {
                try await Task.detached { try ExportService.export(sessions:source,models:models,estimates:estimates,to:destination) }.value
                self.notice = "Archive exported with UTC timestamps, missing values, provenance, and model versions."
            }
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
    }
    static func tags(_ text: String) -> [String] { Array(Set(text.split(separator:",").map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted() }
}
func timeString(_ seconds: Double) -> String { String(format:"%d:%02d",max(0,Int(seconds))/60,max(0,Int(seconds))%60) }

func eventTimeString(_ seconds: Double) -> String { String(format:"%d:%05.2f",max(0,Int(seconds))/60,max(0,seconds).truncatingRemainder(dividingBy:60)) }
