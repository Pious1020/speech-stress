import XCTest
import CSQLite
@testable import SpeechStressCore

final class AdversarialTests: XCTestCase {
    func testShortRepeatedWaveformIsNotSkippedByLongWindowAssumption() {
        let pcm: [Float] = (0..<12800).map { i in
            let t = Double(i % 2560)/16000
            return Float(0.3*sin(2 * .pi*(200*t+2500*t*t)))
        }
        let observations = AudioFeatureExtractor().extract(pcm)
        XCTAssertTrue(SpeechEventDetector().detect(observations).contains { $0.label == .repetition })
    }
    func testClipFeaturesCannotDependOnSurroundingRecordingSpeechMask() {
        let tone = (0..<16000).map { Float(0.003*sin(2 * .pi*200*Double($0)/16000)) }
        let measured = AudioFeatureExtractor().extract(tone)
        let contextChanged = measured.map { o in var copy = o; copy.speech = !o.speech; return copy }
        XCTAssertEqual(ClipFeatureEncoder.encode(measured),ClipFeatureEncoder.encode(contextChanged),"The same clip must have the same training/inference features regardless of the parent recording's energy threshold")
    }
    func testPitchSweepIncludesDeclaredLowerAndUpperBoundaries() {
        for frequency in [60.0,65,80,100,150,200,300,350,400] {
            let tone = (0..<16000).map { Float(0.3*sin(2 * .pi*frequency*Double($0)/16000)) }
            let pitches = AudioFeatureExtractor().extract(tone).compactMap(\.pitch)
            XCTAssertGreaterThan(pitches.count,30,"\(frequency) Hz should be measurable")
            XCTAssertEqual(Math.mean(pitches),frequency,accuracy:frequency*0.04,"Boundary/octave error at \(frequency) Hz")
        }
    }
    func testMissingAudioSpanDoesNotBecomeOneCompletedPause() {
        let a = [AudioObservation(time:0,duration:1,db:-30,speech:true),
                 AudioObservation(time:1,duration:1,db:-80,speech:false),
                 AudioObservation(time:101,duration:1,db:-80,speech:false),
                 AudioObservation(time:102,duration:1,db:-30,speech:true)]
        let w = WindowAggregator.summarize(audio:a,faces:[],events:[],start:0,end:103,camera:false)
        XCTAssertEqual(w.features["meanPauseSeconds"],0)
        XCTAssertEqual(w.features["pausesPerSpeechMinute"],0)
        XCTAssertEqual(w.audioCoverage,4/103,accuracy:1e-10)
    }
    func testNonfiniteWaveformFramesBecomeUnusableMissingPitch() {
        var pcm = [Float](repeating:0.1,count:1600)
        pcm[400] = .nan; pcm[900] = .infinity
        let a = AudioFeatureExtractor().extract(pcm)
        XCTAssertTrue(a.allSatisfy { $0.db.isFinite && $0.clipping.isFinite && $0.bands.allSatisfy(\.isFinite) })
        XCTAssertTrue(a.contains { !$0.usable && $0.pitch == nil })
        XCTAssertNoThrow(try JSONEncoder().encode(a))
    }
    func testCameraReanalysisInvalidatesFittedModels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        var sessions = syntheticSessions()
        for i in sessions.indices { sessions[i].hasCamera = true; sessions[i].cameraID = "fixture" }
        let model = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:sessions[0].captureConfiguration).models.first)
        try await store.save(sessions[0]); try await store.saveModels([model])
        sessions[0].faces = [FaceObservation(time:0,eyeOpening:0.2,mouthOpening:0.4,headMotion:0.1,quality:1,usable:true)]
        try await store.save(sessions[0])
        let models = try await store.models()
        XCTAssertNotNil(models.first?.invalidated)
    }
    func testDuplicateEstimatesInsideOneBatchAreIdempotent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        let s = syntheticSessions()
        let model = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
        let e = try XCTUnwrap(PersonalStressPredictor.estimates(session:s.last!,model:model).first)
        var copy = e; copy.id = UUID()
        try await store.appendEstimates([e,copy,e])
        let saved = try await store.estimates()
        XCTAssertEqual(saved.count,1)
    }
    func testMalformedModelDoesNotProducePlausiblePrediction() throws {
        let s = syntheticSessions()
        var m = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
        m.weights[0] = .nan
        XCTAssertNil(m.predict(s[0].summary().features))
        m.weights[0] = 1; m.scales[0] = 0
        XCTAssertNil(m.predict(s[0].summary().features))
        m.means = []
        XCTAssertNil(m.predict(s[0].summary().features))
    }
    func testInvalidSolverRatesAndReadinessSettingsAreRejected() throws {
        XCTAssertThrowsError(try CalibrationTrainer.solve([[1]],[1,2]))
        XCTAssertThrowsError(try CalibrationTrainer.solve([[.nan]],[1]))
        XCTAssertThrowsError(try CalibrationTrainer.solve([[0]],[1]))
        XCTAssertTrue(AudioFeatureExtractor.resample([1,2],from:16000,to:.infinity).isEmpty)
        XCTAssertTrue(AudioFeatureExtractor.resample([1,2],from:1e-300,to:16000).isEmpty)
        XCTAssertTrue(AudioFeatureExtractor().extract([1,2],offset:.nan).isEmpty)
        var rules = ReadinessRules(); rules.minimumLabelledSeconds = .infinity
        XCTAssertThrowsError(try CalibrationTrainer.train(sessions:syntheticSessions(),scope:.session,configuration:"test",rules:rules))
    }
    func testUnsafeStoredMediaPathCannotEscapeMediaDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        var s = syntheticSessions()[0]
        for path in ["../speechstress.sqlite","/tmp/other.mov","..","", "a/b.mov"] {
            s.mediaFile = path; XCTAssertNil(store.mediaURL(s))
        }
        s.mediaFile = "valid.m4a"; XCTAssertEqual(store.mediaURL(s)?.lastPathComponent,"valid.m4a")
    }
    func testRejectedAndManualEventsDoNotBecomeAutomaticConfirmedDisruptions() throws {
        var s = syntheticSessions()[0]
        var e = SpeechEvent(start:1,end:2,label:.repetition,evidence:"test"); e.state = .rejected
        var manual = SpeechEvent(start:4,end:5,label:.pause,evidence:"test"); manual.source = .manual; manual.state = .confirmed
        s.events = [e,manual]; s.refreshSummaries()
        XCTAssertEqual(s.summary().candidateRate!,60/45,accuracy:1e-9)
        XCTAssertEqual(s.summary().reviewedRate,0)
    }
    func testRandomIntervalPartitionsConserveCoverageAndSpeech() {
        var random = StressRandom(seed:42)
        for _ in 0..<100 {
            let a = (0..<120).map { i in AudioObservation(time:Double(i)*0.25,duration:0.25,db:-30,speech:random.next() > 0.4) }
            let split = 1+random.next()*28
            let whole = WindowAggregator.summarize(audio:a,faces:[],events:[],start:0,end:30,camera:false)
            let left = WindowAggregator.summarize(audio:a,faces:[],events:[],start:0,end:split,camera:false)
            let right = WindowAggregator.summarize(audio:a,faces:[],events:[],start:split,end:30,camera:false)
            XCTAssertEqual(whole.speechSeconds,left.speechSeconds+right.speechSeconds,accuracy:1e-8)
            XCTAssertEqual(left.audioCoverage*split+right.audioCoverage*(30-split),30,accuracy:1e-8)
        }
    }
    func testConcurrentSavesReopenAndCorruptionFailExplicitly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        let sessions = syntheticSessions(count:64)
        try await withThrowingTaskGroup(of:Void.self) { group in
            for s in sessions { group.addTask { try await store.save(s) } }
            try await group.waitForAll()
        }
        let count = try await store.sessions().count
        XCTAssertEqual(count,64)
        let reopened = try RecordingStore(root:dir)
        let again = try await reopened.sessions()
        XCTAssertEqual(Set(again.map(\.id)),Set(sessions.map(\.id)))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("speechstress.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"INSERT INTO sessions VALUES ('broken',x'7b')",nil,nil,nil),SQLITE_OK)
        do { _ = try await reopened.sessions(); XCTFail("Corrupt JSON must not silently drop records") } catch {}
    }
    func testWriteFailureRollsBackEntireEstimateBatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try RecordingStore(root:dir)
        let sessions = syntheticSessions()
        let m = try XCTUnwrap(CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:sessions[0].captureConfiguration).models.first)
        let first = try XCTUnwrap(PersonalStressPredictor.estimates(session:sessions[0],model:m).first)
        let second = try XCTUnwrap(PersonalStressPredictor.estimates(session:sessions[1],model:m).first)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("speechstress.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "CREATE TRIGGER fail_test_write BEFORE INSERT ON estimates WHEN NEW.id='\(second.id.uuidString)' BEGIN SELECT RAISE(ABORT,'injected write failure'); END;"
        XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK)
        do { try await store.appendEstimates([first,second]); XCTFail("Injected failure should be reported") } catch {}
        let remaining = try await store.estimates(); XCTAssertTrue(remaining.isEmpty,"First write must roll back with the failed second write")
        XCTAssertEqual(sqlite3_exec(db,"DROP TRIGGER fail_test_write",nil,nil,nil),SQLITE_OK)
        try await store.appendEstimates([first,second])
        let recovered = try await store.estimates(); XCTAssertEqual(recovered.count,2)
    }
    func testOneHourObservationsHaveBoundedFiniteSummaries() {
        let a = (0..<180000).map { i in
            AudioObservation(time:Double(i)*0.02,duration:0.02,db:-30,pitch:170,speech:i % 250 < 200,bands:[1,2,3,4,5,6])
        }
        let begin = Date()
        let events = SpeechEventDetector().detect(a)
        let windows = WindowAggregator.windows(audio:a,faces:[],events:events,duration:3600,camera:false)
        XCTAssertEqual(windows.count,120)
        XCTAssertTrue(windows.allSatisfy { $0.features.values.allSatisfy(\.isFinite) && (0...1).contains($0.audioCoverage) })
        XCTAssertLessThanOrEqual(events.count,3600)
        print("STRESS one-hour observations: \(a.count) frames, \(events.count) events, \(Date().timeIntervalSince(begin)) seconds")
    }
}

struct StressRandom {
    var seed: UInt64
    mutating func next() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11)/9007199254740992 }
}
