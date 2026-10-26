import XCTest
import AVFoundation
import AVKit
import CoreVideo
@testable import SpeechStressApp
@testable import SpeechStressCore

final class NativeTests: XCTestCase {
    private func fixture(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate:48000,channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:240000)!
        buffer.frameLength = 240000
        for i in 0..<240000 {
            let t = Double(i)/48000
            buffer.floatChannelData![0][i] = (t >= 0.4 && t < 2.3) || (t >= 3.5 && t < 4.6) ? Float(0.3*sin(2 * .pi*200*t)) : 0
        }
        let file = try AVAudioFile(forWriting:url,settings:format.settings)
        try file.write(from:buffer)
    }
    func testRealAudioDecodeResamplingAnalysisAndReviewedWAVExport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        try FileManager.default.createDirectory(at:dir.appendingPathComponent("Media"),withIntermediateDirectories:true)
        let url = dir.appendingPathComponent("Media/fixture.wav")
        try fixture(at:url)
        var session = RecordingSession(title:"SYNTHETIC native pipeline",hasCamera:false,microphoneID:"fixture")
        session.status = .complete; session.mediaFile = "fixture.wav"
        var analyzed = try await SessionAnalyzer().analyze(session,url:url,settings:.init()) { _,_ in }
        XCTAssertEqual(analyzed.duration,5,accuracy:0.01)
        XCTAssertGreaterThan(analyzed.audio.count,200)
        XCTAssertTrue(analyzed.faces.isEmpty)
        XCTAssertEqual(Math.mean(analyzed.audio.filter { $0.time > 0.5 && $0.time < 2.1 }.compactMap(\.pitch)),200,accuracy:8)
        let index = try XCTUnwrap(analyzed.events.firstIndex { $0.label == .prolongation })
        XCTAssertLessThan(analyzed.events[index].start,0.5)
        analyzed.events[index].state = .confirmed
        let clips = dir.appendingPathComponent("Export")
        let count = try await ReviewedClipExporter().export(sessions:[analyzed],root:dir,to:clips)
        XCTAssertEqual(count,1)
        let line = try String(contentsOf:clips.appendingPathComponent("manifest.jsonl"),encoding:.utf8).split(separator:"\n")[0]
        let row = try JSONDecoder().decode(ClipManifestRow.self,from:Data(line.utf8))
        XCTAssertEqual(row.group,analyzed.id.uuidString); XCTAssertEqual(row.label,"prolongation")
        XCTAssertEqual(row.features?.count,22)
        let exported = try AVAudioFile(forReading:clips.appendingPathComponent(row.path))
        XCTAssertEqual(exported.fileFormat.sampleRate,16000)
        XCTAssertEqual(exported.fileFormat.channelCount,1)
        XCTAssertEqual(Double(exported.length)/16000,row.end_s-row.start_s,accuracy:0.02)
        var clipSession = RecordingSession(title:"SYNTHETIC exported clip",hasCamera:false,microphoneID:"test"); clipSession.status = .complete
        let measuredClip = try await SessionAnalyzer().analyze(clipSession,url:clips.appendingPathComponent(row.path),settings:.init()) { _,_ in }
        let encodedClip = try XCTUnwrap(ClipFeatureEncoder.encode(measuredClip.audio))
        for (actual,expected) in zip(try XCTUnwrap(row.features),encodedClip) { XCTAssertEqual(actual,expected,accuracy:0.015,"Manifest must describe the actual exported PCM, including its local threshold") }
        if let modelPath = ProcessInfo.processInfo.environment["SPEECHSTRESS_COREML_FIXTURE"] {
            let detector = try CoreMLClipDetector(url:URL(fileURLWithPath:modelPath))
            let angularFrequency: Double = 2.0*Double.pi*200.0/16000.0
            let tone: [Float] = (0..<48000).map { i in Float(0.3*sin(angularFrequency*Double(i))) }
            let observations = AudioFeatureExtractor().extract(tone)
            let candidates = try detector.detect(observations)
            XCTAssertFalse(candidates.isEmpty,"The explicitly synthetic trained fixture should exercise actual native Core ML inference.")
            for event in candidates {
                XCTAssertEqual(event.source,EventSource.learned); XCTAssertEqual(event.state,ReviewState.unreviewed)
                XCTAssertEqual(event.granularity,3); XCTAssertEqual(event.detectorVersion,detector.version)
            }
        }
        // Verify both implementations against an optional Python parity fixture without polluting app history.
        if let parityDir = ProcessInfo.processInfo.environment["SPEECHSTRESS_PARITY_DIR"] {
            try FileManager.default.createDirectory(atPath:parityDir,withIntermediateDirectories:true)
            let target = URL(fileURLWithPath:parityDir)
            try Data(contentsOf:url).write(to:target.appendingPathComponent("native_fixture.wav"),options:.atomic)
            // Python WAV reader accepts PCM16, so provide the native exported clip instead.
            try Data(contentsOf:clips.appendingPathComponent(row.path)).write(to:target.appendingPathComponent("native_clip.wav"),options:.atomic)
            let asset = AVURLAsset(url:clips.appendingPathComponent(row.path))
            let duration = try await asset.load(.duration).seconds
            var clip = RecordingSession(title:"Parity fixture",hasCamera:false,microphoneID:"fixture"); clip.status = .complete; clip.duration = duration
            let measured = try await SessionAnalyzer().analyze(clip,url:clips.appendingPathComponent(row.path),settings:.init()) { _,_ in }
            try JSONEncoder().encode(ClipFeatureEncoder.encode(measured.audio)!).write(to:target.appendingPathComponent("native_features.json"))
        }
    }
    func testSynchronizedMovieDecodeCameraSamplingAndMissingFaceCoverage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let audioURL = dir.appendingPathComponent("source.wav"), movieURL = dir.appendingPathComponent("synthetic.mov")
        try fixture(at:audioURL)
        let source = AVURLAsset(url:audioURL)
        let tracks = try await source.loadTracks(withMediaType:.audio)
        let audioTrack = try XCTUnwrap(tracks.first)
        let videoURL = dir.appendingPathComponent("video.mov")
        let writer = try AVAssetWriter(outputURL:videoURL,fileType:.mov)
        let vi = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:320,AVVideoHeightKey:240])
        writer.add(vi)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:vi,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:320,kCVPixelBufferHeightKey as String:240])
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime:.zero)
        for frame in 0..<120 {
            var attempts = 0
            while !vi.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds:1_000_000); attempts += 1
                if attempts > 5000 { throw DataError.media("Synthetic video encoder stalled") }
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,320,240,kCVPixelFormatType_32BGRA,nil,&buffer) == kCVReturnSuccess, let buffer else { throw DataError.media("Test video allocation failed") }
            CVPixelBufferLockBaseAddress(buffer,[])
            memset(CVPixelBufferGetBaseAddress(buffer),0,CVPixelBufferGetBytesPerRow(buffer)*240)
            CVPixelBufferUnlockBaseAddress(buffer,[])
            XCTAssertTrue(adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(frame),timescale:24)))
        }
        vi.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status,.completed,writer.error?.localizedDescription ?? "")
        let videoAsset = AVURLAsset(url:videoURL)
        let videoTracks = try await videoAsset.loadTracks(withMediaType:.video)
        let composition = AVMutableComposition()
        let audioCompositionTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid))
        let videoCompositionTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid))
        let range = CMTimeRange(start:.zero,duration:CMTime(seconds:5,preferredTimescale:600))
        try audioCompositionTrack.insertTimeRange(range,of:audioTrack,at:.zero)
        try videoCompositionTrack.insertTimeRange(range,of:XCTUnwrap(videoTracks.first),at:.zero)
        let exporter = try XCTUnwrap(AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality))
        if #available(macOS 15.0, *) { try await exporter.export(to:movieURL,as:.mov) }
        else { exporter.outputURL = movieURL; exporter.outputFileType = .mov; await exporter.export() }
        var s = RecordingSession(title:"SYNTHETIC synchronized movie",hasCamera:true,microphoneID:"fixture",cameraID:"fixture")
        s.status = .complete
        let analyzed = try await SessionAnalyzer().analyze(s,url:movieURL,settings:.init()) { _,_ in }
        XCTAssertEqual(analyzed.duration,5,accuracy:0.15)
        XCTAssertGreaterThan(analyzed.faces.count,20); XCTAssertLessThan(analyzed.faces.count,30)
        XCTAssertTrue(analyzed.faces.allSatisfy { !$0.usable && $0.mouthOpening == nil })
        XCTAssertGreaterThan(analyzed.summary().audioCoverage,0.9)
        XCTAssertEqual(analyzed.summary().faceCoverage,0)
        XCTAssertNil(analyzed.summary().features["mouthOpening"])
        XCTAssertTrue(analyzed.audio.allSatisfy { $0.time >= 0 && $0.time <= analyzed.duration })
    }
    func testNativeAppKitPlayerCanBeCreated() async {
        await MainActor.run {
            let view = AVPlayerView()
            view.controlsStyle = .inline
            view.player = AVPlayer()
            XCTAssertNotNil(view.player)
        }
    }
    func testVisionNoFaceIsMissingRatherThanZeroGeometry() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault,64,64,kCVPixelFormatType_32BGRA,nil,&buffer),kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer,[])
        memset(CVPixelBufferGetBaseAddress(pixelBuffer),0,CVPixelBufferGetBytesPerRow(pixelBuffer)*64)
        CVPixelBufferUnlockBaseAddress(pixelBuffer,[])
        var extractor = FaceFeatureExtractor()
        let result = extractor.extract(buffer:pixelBuffer,time:2,orientation:.up)
        XCTAssertEqual(result.time,2); XCTAssertFalse(result.usable)
        XCTAssertNil(result.eyeOpening); XCTAssertNil(result.mouthOpening); XCTAssertNil(result.headMotion)
    }
    func testPermissionsCanBeInspectedWithoutRequestingSensorAccess() {
        let audio = AVCaptureDevice.authorizationStatus(for:.audio)
        let camera = AVCaptureDevice.authorizationStatus(for:.video)
        print("Live sensor authorization: microphone=\(audio.rawValue), camera=\(camera.rawValue) (0=not determined, 3=authorized)")
        XCTAssertTrue([0,1,2,3].contains(audio.rawValue)); XCTAssertTrue([0,1,2,3].contains(camera.rawValue))
    }
}
