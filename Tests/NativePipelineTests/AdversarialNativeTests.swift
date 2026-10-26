import XCTest
import AVFoundation
@testable import SpeechStressApp
@testable import SpeechStressCore

final class AdversarialNativeTests: XCTestCase {
    func testOptionalCoreMLRejectsMalformedMetadataAndCorruptModel() throws {
        guard let path = ProcessInfo.processInfo.environment["SPEECHSTRESS_INVALID_MODELS"] else { throw XCTSkip("Optional invalid Core ML fixtures required") }
        for name in ["old-version","duplicate-classes","wrong-output-count","corrupt"] {
            let url = URL(fileURLWithPath:path).appendingPathComponent(name+".mlmodel")
            XCTAssertTrue(FileManager.default.fileExists(atPath:url.path),"Missing fixture: \(name)")
            XCTAssertThrowsError(try CoreMLClipDetector(url:url),name)
        }
    }
    private func writeWave(_ url: URL, rate: Double, channels: AVAudioChannelCount, seconds: Double) throws {
        let f = AVAudioFormat(standardFormatWithSampleRate:rate,channels:channels)!
        let n = AVAudioFrameCount(rate*seconds)
        let b = AVAudioPCMBuffer(pcmFormat:f,frameCapacity:n)!; b.frameLength = n
        for c in 0..<Int(channels) { for i in 0..<Int(n) {
            let t = Double(i)/rate
            b.floatChannelData![c][i] = Float(0.25*sin(2 * .pi*(150*t+2*t*t)))
        } }
        let file = try AVAudioFile(forWriting:url,settings:f.settings); try file.write(from:b)
    }
    func testAudioFormatMatrixAndTwentySecondChunkBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for (rate,channels,seconds) in [(8000.0,1,1.0),(44100,2,1.13),(48000,1,20.37),(96000,2,0.7)] {
            let url = root.appendingPathComponent("\(Int(rate)).wav")
            try writeWave(url,rate:rate,channels:AVAudioChannelCount(channels),seconds:seconds)
            var s = RecordingSession(title:"SYNTHETIC format matrix",hasCamera:false,microphoneID:"test"); s.status = .complete
            let result = try await SessionAnalyzer().analyze(s,url:url,settings:.init()) { _,_ in }
            XCTAssertEqual(result.duration,seconds,accuracy:0.001)
            XCTAssertGreaterThan(result.summary().audioCoverage,0.94)
            XCTAssertTrue(zip(result.audio,result.audio.dropFirst()).allSatisfy { abs($1.time-$0.time-0.02) < 0.0001 },"No repeated or omitted hop at 20 s")
            XCTAssertTrue(result.audio.allSatisfy { $0.time >= 0 && $0.time+$0.duration <= seconds+0.001 && $0.db.isFinite })
            XCTAssertTrue(result.events.allSatisfy { $0.start >= 0 && $0.end <= seconds+0.001 && $0.state == .unreviewed })
        }
    }
    func testMissingCorruptAndTruncatedMediaFailWithoutFabricatedObservations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let s = RecordingSession(title:"SYNTHETIC broken media",hasCamera:false,microphoneID:"test")
        for name in ["missing.mov","empty.wav","garbage.mov"] {
            let url = root.appendingPathComponent(name)
            if name == "empty.wav" { try Data().write(to:url) }
            if name == "garbage.mov" { try Data(repeating:0xF0,count:4096).write(to:url) }
            do { _ = try await SessionAnalyzer().analyze(s,url:url,settings:.init()) { _,_ in }; XCTFail("Invalid media must fail") } catch {}
        }
        let url = root.appendingPathComponent("truncated.wav")
        try writeWave(url,rate:48000,channels:1,seconds:1)
        let bytes = try Data(contentsOf:url); try bytes.prefix(24).write(to:url)
        do { _ = try await SessionAnalyzer().analyze(s,url:url,settings:.init()) { _,_ in }; XCTFail("Truncated header must fail") } catch {}
    }
    func testCancellationAndReviewedAnnotationPreservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let url = root.appendingPathComponent("fixture.wav")
        try writeWave(url,rate:16000,channels:1,seconds:3)
        var s = RecordingSession(title:"SYNTHETIC annotations",hasCamera:false,microphoneID:"test"); s.status = .incomplete
        var e = SpeechEvent(start:0.5,end:1.5,label:.repetition,evidence:"corrected"); e.state = .rejected
        var manual = SpeechEvent(start:2,end:2.5,label:.unsure,evidence:"manual"); manual.source = .manual
        s.events = [e,manual]
        let result = try await SessionAnalyzer().analyze(s,url:url,settings:.init()) { _,_ in }
        XCTAssertEqual(result.status,.incomplete)
        XCTAssertTrue(result.events.contains(e)); XCTAssertTrue(result.events.contains(manual))
        let input = s
        let task = Task { try await SessionAnalyzer().analyze(input,url:url,settings:.init()) { _,_ in } }
        task.cancel()
        do { _ = try await task.value; XCTFail("Canceled analysis must not complete") } catch is CancellationError {} catch { XCTFail("Unexpected cancellation error: \(error)") }
    }
    func testRealRecordingSnapshotReanalysisAndReadiness() async throws {
        guard let path = ProcessInfo.processInfo.environment["SPEECHSTRESS_REAL_DATA_DIR"] else { throw XCTSkip("Explicit private snapshot required") }
        let root = URL(fileURLWithPath:path)
        let store = try RecordingStore(root:root)
        let sessions = try await store.sessions()
        XCTAssertFalse(sessions.isEmpty)
        var summary: [[String:Any]] = []
        for s in sessions {
            guard let url = store.mediaURL(s), FileManager.default.fileExists(atPath:url.path) else { continue }
            let result = try await SessionAnalyzer().analyze(s,url:url,settings:.init()) { _,_ in }
            XCTAssertEqual(result.duration,s.duration,accuracy:0.1)
            XCTAssertFalse(result.audio.isEmpty)
            XCTAssertTrue((0...1).contains(result.summary().audioCoverage))
            XCTAssertTrue(result.audio.allSatisfy { $0.db.isFinite && $0.time >= 0 })
            XCTAssertTrue(result.events.allSatisfy { $0.start >= 0 && $0.end <= result.duration+0.001 })
            XCTAssertEqual(result.ratings,s.ratings)
            if result.hasCamera { XCTAssertTrue((0...1).contains(result.summary().faceCoverage ?? 0)) }
            let outcome = try CalibrationTrainer.train(sessions:[result],scope:.interval,configuration:result.captureConfiguration)
            XCTAssertTrue(outcome.models.isEmpty,"One real rating must not enable a model")
            summary.append(["camera":s.hasCamera,"duration_s":result.duration,"audio_frames":result.audio.count,"face_frames":result.faces.count,"audio_coverage":result.summary().audioCoverage,"face_coverage":result.summary().faceCoverage as Any? ?? NSNull(),"candidates":result.events.count,"ratings_preserved":result.ratings.count])
        }
        print("REAL_AUDIT "+String(data:try JSONSerialization.data(withJSONObject:summary,options:.sortedKeys),encoding:.utf8)!)
    }
}
