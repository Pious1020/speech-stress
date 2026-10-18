import Foundation
import CSQLite

public actor RecordingStore {
    public nonisolated let root: URL
    private var db: OpaquePointer?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    public init(root: URL) throws {
        self.root = root
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let milliseconds = try? value.decode(Double.self) { return Date(timeIntervalSince1970:milliseconds/1000) }
            let text = try value.decode(String.self)
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from:text) { return date }
            formatter.formatOptions.insert(.withFractionalSeconds)
            if let date = formatter.date(from:text) { return date }
            throw DataError.database("Unrecognized stored timestamp.")
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Media"), withIntermediateDirectories: true, attributes:[.posixPermissions:0o700])
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:root.path)
        let path = root.appendingPathComponent("speechstress.sqlite").path
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw DataError.database("Cannot open local database.") }
        db = handle
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path)
        sqlite3_busy_timeout(handle,5000)
        func exec(_ sql: String) throws {
            guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else { throw DataError.database(String(cString: sqlite3_errmsg(handle))) }
        }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(handle,"PRAGMA user_version",-1,&stmt,nil)
        let version = sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt,0) : 0
        sqlite3_finalize(stmt)
        guard version <= AppInfo.schemaVersion else { sqlite3_close(handle); db = nil; throw DataError.database("This database was created by a newer app. Keep it and update the app.") }
        try exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON;")
        try exec("BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, document BLOB NOT NULL); CREATE TABLE IF NOT EXISTS models (id TEXT PRIMARY KEY, document BLOB NOT NULL); CREATE TABLE IF NOT EXISTS estimates (id TEXT PRIMARY KEY, document BLOB NOT NULL); PRAGMA user_version=1; COMMIT;")
    }
    deinit { sqlite3_close(db) }
    public nonisolated func mediaURL(_ session: RecordingSession) -> URL? {
        guard let file = session.mediaFile, !file.isEmpty, file != ".", file != "..",
              !file.contains("/"), !file.contains("\\"), !file.contains("\0") else { return nil }
        return root.appendingPathComponent("Media").appendingPathComponent(file)
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw DataError.database(String(cString: sqlite3_errmsg(db))) }
    }
    private func put<T: Encodable>(_ item: T, id: UUID, table: String) throws {
        let data = try encoder.encode(item)
        var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db,"INSERT OR REPLACE INTO \(table) (id,document) VALUES (?,?)",-1,&stmt,nil) == SQLITE_OK else { throw DataError.database("Cannot prepare database write.") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt,1,id.uuidString,-1,transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt,2,$0.baseAddress,Int32(data.count),transient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DataError.database(String(cString: sqlite3_errmsg(db))) }
    }
    private func all<T: Decodable>(_ type: T.Type, table: String) throws -> [T] {
        var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db,"SELECT document FROM \(table)",-1,&stmt,nil) == SQLITE_OK else { throw DataError.database("Cannot read database.") }
        var output: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, let pointer = sqlite3_column_blob(stmt,0) else { throw DataError.database("Cannot read database row.") }
            output.append(try decoder.decode(type,from: Data(bytes: pointer,count: Int(sqlite3_column_bytes(stmt,0)))))
        }
        return output
    }
    public func sessions() throws -> [RecordingSession] { try all(RecordingSession.self,table:"sessions").sorted { $0.createdAt > $1.createdAt } }
    public func models() throws -> [PersonalModel] { try all(PersonalModel.self,table:"models").sorted { $0.createdAt > $1.createdAt } }
    public func estimates() throws -> [StressEstimate] { try all(StressEstimate.self,table:"estimates") }
    public func save(_ session: RecordingSession) throws {
        let old = try sessions().first { $0.id == session.id }
        try execute("BEGIN IMMEDIATE")
        do {
            try put(session,id:session.id,table:"sessions")
            if let old, old.ratings != session.ratings || old.analysisVersion != session.analysisVersion || old.audio != session.audio || old.faces != session.faces || old.duration != session.duration || old.captureConfiguration != session.captureConfiguration || old.status != session.status {
                for var model in try models() where model.sessionIDs.contains(session.id) {
                    model.invalidated = "Training material changed. Explicitly retrain to use corrected labels or analysis. Historical estimates retain their original version."
                    try put(model,id:model.id,table:"models")
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func saveModels(_ models: [PersonalModel]) throws {
        try execute("BEGIN IMMEDIATE")
        do { for m in models { try put(m,id:m.id,table:"models") }; try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }
    public func appendEstimates(_ new: [StressEstimate]) throws {
        let existing = try estimates()
        struct Key: Hashable { let model: UUID; let session: UUID; let start: Double; let end: Double }
        func key(_ e: StressEstimate) -> Key { Key(model:e.modelID,session:e.sessionID,start:e.start,end:e.end) }
        var seen = Set(existing.map(key))
        try execute("BEGIN IMMEDIATE")
        do {
            for e in new where seen.insert(key(e)).inserted { try put(e,id:e.id,table:"estimates") }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func recoverInterrupted() throws {
        for var s in try sessions() where s.status == .recording || s.status == .analyzing {
            s.status = .incomplete; s.failure = "Recording or analysis was interrupted. Replay any surviving media, then explicitly analyze again."
            try save(s)
        }
    }
    public func deleteSession(_ session: RecordingSession) throws {
        // Clear models and estimates before deleting any training material, including evaluation material.
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM models; DELETE FROM estimates;")
            var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
            sqlite3_prepare_v2(db,"DELETE FROM sessions WHERE id=?",-1,&stmt,nil)
            let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt,1,session.id.uuidString,-1,transient)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw DataError.database("Session deletion failed.") }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        if let url = mediaURL(session), FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }
    public func deleteModels() throws { try execute("DELETE FROM models; DELETE FROM estimates; PRAGMA wal_checkpoint(TRUNCATE);") }
    public func deleteAll() throws {
        try execute("BEGIN IMMEDIATE; DELETE FROM sessions; DELETE FROM models; DELETE FROM estimates; COMMIT; PRAGMA wal_checkpoint(TRUNCATE); VACUUM;")
        let media = root.appendingPathComponent("Media")
        for url in try FileManager.default.contentsOfDirectory(at:media,includingPropertiesForKeys:nil) { try FileManager.default.removeItem(at:url) }
    }
    public func applyRetention(days: Int) throws {
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days)*86400)
        for var s in try sessions() where s.createdAt < cutoff && s.status != .recording && s.status != .analyzing {
            if let url = mediaURL(s), FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
            s.mediaFile = nil; try save(s)
        }
    }
}
public enum ExportService {
    public static func csv(_ fields: [String]) -> String { fields.map { "\""+$0.replacingOccurrences(of:"\"",with:"\"\"")+"\"" }.joined(separator:",") }
    public static func export(sessions: [RecordingSession], models: [PersonalModel], estimates: [StressEstimate], to directory: URL) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        struct Archive: Encodable { let schemaVersion: Int; let exportedAt: Date; let timeConvention: String; let sessions: [RecordingSession]; let models: [PersonalModel]; let estimates: [StressEstimate] }
        try encoder.encode(Archive(schemaVersion:AppInfo.schemaVersion,exportedAt:Date(),timeConvention:"UTC ISO 8601 dates; all offsets/durations in seconds from original media start",sessions:sessions,models:models,estimates:estimates)).write(to:directory.appendingPathComponent("archive.json"),options:.atomic)
        var ratings = [csv(["session_id","session_utc","rating_id","scope","start_s","end_s","reported_stress_0_10"])]
        var events = [csv(["session_id","event_id","start_s","end_s","label","review_state","source","detector_version","granularity_s","similarity_not_probability","evidence"])]
        var windows = [csv(["session_id","start_s","end_s","usable_speech_s","audio_coverage","face_coverage","clipping_fraction","candidate_per_speech_min","confirmed_event_per_speech_min","features_json"])]
        let formatter = ISO8601DateFormatter()
        for s in sessions {
            for r in s.ratings { ratings.append(csv([s.id.uuidString,formatter.string(from:s.createdAt),r.id.uuidString,r.scope.rawValue,"\(r.start)","\(r.end)","\(r.value)"])) }
            for e in s.events { events.append(csv([s.id.uuidString,e.id.uuidString,"\(e.start)","\(e.end)",e.label.rawValue,e.state.rawValue,e.source.rawValue,e.detectorVersion,"\(e.granularity)",e.score.map(String.init(describing:)) ?? "",e.evidence])) }
            for w in s.windows { windows.append(csv([s.id.uuidString,"\(w.start)","\(w.end)","\(w.speechSeconds)","\(w.audioCoverage)",w.faceCoverage.map(String.init(describing:)) ?? "","\(w.clippingFraction)",w.candidateRate.map(String.init(describing:)) ?? "",w.reviewedRate.map(String.init(describing:)) ?? "",String(data:try encoder.encode(w.features),encoding:.utf8)!])) }
        }
        var predictions = [csv(["session_id","model_id","model_version","scope","start_s","end_s","estimated_stress_0_10"])]
        for e in estimates { predictions.append(csv([e.sessionID.uuidString,e.modelID.uuidString,e.modelVersion,e.scope.rawValue,"\(e.start)","\(e.end)","\(e.value)"])) }
        for (name,rows) in [("ratings.csv",ratings),("events.csv",events),("windows.csv",windows),("estimates.csv",predictions)] { try (rows.joined(separator:"\n")+"\n").write(to:directory.appendingPathComponent(name),atomically:true,encoding:.utf8) }
        try "Missing fields are empty, never zeros. Rates use usable speech minutes. Confirmed rates exclude ordinary pauses and unsure. Raw acoustic candidates include rejected candidates; inspect review_state. Media are not copied by this archive. Model artifacts and estimates preserve versions. Geometric features use face-relative units; pitch Hz; level dBFS; pause seconds. See archive.json for complete observations, notes, tags, and model evaluation.\n".write(to:directory.appendingPathComponent("README.txt"),atomically:true,encoding:.utf8)
    }
}
