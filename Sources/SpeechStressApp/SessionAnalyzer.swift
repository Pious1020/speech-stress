import Foundation
import AVFoundation
import Vision
import ImageIO
import SpeechStressCore

struct FaceFeatureExtractor {
    private var previous: (center: CGPoint, width: Double, time: Double)?
    mutating func extract(buffer: CVPixelBuffer, time: Double, orientation: CGImagePropertyOrientation) -> SpeechStressCore.FaceObservation {
        let request = VNDetectFaceLandmarksRequest()
        do {
            try VNImageRequestHandler(cvPixelBuffer:buffer,orientation:orientation,options:[:]).perform([request])
            guard let faces = request.results, faces.count == 1, let face = faces.first, face.confidence >= 0.7, face.boundingBox.width >= 0.1, let landmarks = face.landmarks else {
                previous = nil; return SpeechStressCore.FaceObservation(time:time,eyeOpening:nil,mouthOpening:nil,headMotion:nil,quality:0,usable:false)
            }
            let box = face.boundingBox
            let rotated = [CGImagePropertyOrientation.left,.right,.leftMirrored,.rightMirrored].contains(orientation)
            let imageWidth = Double(rotated ? CVPixelBufferGetHeight(buffer) : CVPixelBufferGetWidth(buffer))
            let imageHeight = Double(rotated ? CVPixelBufferGetWidth(buffer) : CVPixelBufferGetHeight(buffer))
            func opening(_ region: VNFaceLandmarkRegion2D?) -> Double? {
                guard let region, region.pointCount >= 4 else { return nil }
                let points = region.normalizedPoints
                let xs = points.map { Double($0.x)*Double(box.width)*imageWidth }, ys = points.map { Double($0.y)*Double(box.height)*imageHeight }
                let width = (xs.max() ?? 0)-(xs.min() ?? 0), height = (ys.max() ?? 0)-(ys.min() ?? 0)
                return width > 1 ? height/width : nil
            }
            let eyes = [opening(landmarks.leftEye),opening(landmarks.rightEye)].compactMap { $0 }
            let mouth = opening(landmarks.innerLips)
            let center = CGPoint(x:box.midX*imageWidth,y:box.midY*imageHeight), width = Double(box.width)*imageWidth
            var motion: Double?
            if let p = previous, time-p.time > 0, time-p.time < 0.5 {
                let displacement = hypot(center.x-p.center.x,center.y-p.center.y)/max(1,width)
                // Reset association on a sudden identity/position change.
                if displacement < 0.5 && abs(log(width/p.width)) < 0.4 { motion = displacement/(time-p.time) }
            }
            previous = (center,width,time)
            return SpeechStressCore.FaceObservation(time:time,eyeOpening:eyes.isEmpty ? nil : Math.mean(eyes),mouthOpening:mouth,headMotion:motion,quality:Double(face.confidence),usable:mouth != nil && eyes.count == 2)
        } catch { previous = nil; return SpeechStressCore.FaceObservation(time:time,eyeOpening:nil,mouthOpening:nil,headMotion:nil,quality:0,usable:false) }
    }
}
actor SessionAnalyzer {
    private let replacementDetector: SpeechEventDetecting?
    init(detector: SpeechEventDetecting? = nil) { replacementDetector = detector }
    func analyze(_ original: RecordingSession, url: URL, settings: DetectorSettings, progress: @escaping @Sendable (Double, String) -> Void) async throws -> RecordingSession {
        let asset = AVURLAsset(url:url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw DataError.media("Recording has no readable duration.") }
        let audioTracks = try await asset.loadTracks(withMediaType:.audio)
        guard let track = audioTracks.first else { throw DataError.media("Recording contains no microphone audio.") }
        let reader = try AVAssetReader(asset:asset)
        let output = AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:16000,AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:32,AVLinearPCMIsFloatKey:true,AVLinearPCMIsNonInterleaved:false])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw DataError.media("The recorded audio format cannot be decoded.") }; reader.add(output)
        guard reader.startReading() else { throw reader.error ?? DataError.media("Cannot decode recording.") }
        var audio: [AudioObservation] = [], pending: [Float] = [], offset = 0.0, expected: Double?
        let extractor = AudioFeatureExtractor()
        func flush() {
            if pending.count >= 640 { audio.append(contentsOf:extractor.extract(pending,offset:offset)) }
            pending.removeAll(keepingCapacity:true)
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let count = CMBlockBufferGetDataLength(block)/4
            var floats = [Float](repeating:0,count:count)
            let rc = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:count*4,destination:$0.baseAddress!) }
            guard rc == kCMBlockBufferNoErr else { throw DataError.media("Cannot read decoded audio samples.") }
            if let e = expected, abs(e-time) > 0.01 { flush(); offset = time }
            if pending.isEmpty { offset = time }
            expected = time+Double(count)/16000; pending.append(contentsOf:floats)
            while pending.count >= 320320 {
                audio.append(contentsOf:extractor.extract(Array(pending.prefix(320320)),offset:offset))
                pending.removeFirst(320000); offset += 20
                progress(min(0.65,offset/duration*0.65),"Measuring voice and pauses")
            }
        }
        flush()
        guard reader.status == .completed else { throw reader.error ?? DataError.media("Audio decoding was interrupted.") }
        var faces: [SpeechStressCore.FaceObservation] = []
        let videoTracks = try await asset.loadTracks(withMediaType:.video)
        if original.hasCamera, let videoTrack = videoTracks.first {
            let videoReader = try AVAssetReader(asset:asset)
            let vo = AVAssetReaderTrackOutput(track:videoTrack,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA]); vo.alwaysCopiesSampleData = false
            let transform = try await videoTrack.load(.preferredTransform)
            let orientation: CGImagePropertyOrientation = abs(transform.b) > 0.5 ? (transform.b > 0 ? .right : .left) : (transform.a < 0 ? .down : .up)
            guard videoReader.canAdd(vo) else { throw DataError.media("Cannot decode the video track.") }; videoReader.add(vo)
            guard videoReader.startReading() else { throw videoReader.error ?? DataError.media("Cannot start camera analysis.") }
            var next = 0.0, faceExtractor = FaceFeatureExtractor()
            while let sample = vo.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard time >= next, let image = CMSampleBufferGetImageBuffer(sample) else { continue }
                next = time+0.195
                faces.append(faceExtractor.extract(buffer:image,time:time,orientation:orientation))
                if faces.count % 25 == 0 { progress(0.65+min(0.3,time/duration*0.3),"Measuring visible face geometry") }
            }
            guard videoReader.status == .completed else { throw videoReader.error ?? DataError.media("Video decoding was interrupted.") }
        }
        var result = original
        result.duration = duration; result.audio = audio; result.faces = faces
        let detector: SpeechEventDetecting = replacementDetector ?? SpeechEventDetector(settings:settings)
        let candidates = try detector.detect(audio)
        let reviewed = original.events.filter { $0.state != .unreviewed || $0.source == .manual }
        result.events = reviewed + candidates.filter { c in !reviewed.contains { r in r.label == c.label && max(r.start,c.start) < min(r.end,c.end) } }
        result.events.sort { $0.start < $1.start }; result.analysisVersion = AppInfo.analysisVersion
        result.status = original.status == .incomplete ? .incomplete : .complete
        result.refreshSummaries(); progress(1,"Analysis complete")
        return result
    }
}

struct ClipManifestRow: Codable {
    var path: String
    var group: String
    var session_id: String
    var event_id: String
    var label: String
    var start_s: Double
    var end_s: Double
    var source: String
    var detector_version: String
    var granularity_s: Double
    var features: [Double]?
    var feature_version: String = ClipFeatureEncoder.version
    var licence: String = "Private local recording; obtain permission before sharing"
}
actor ReviewedClipExporter {
    func export(sessions: [RecordingSession], root: URL, to directory: URL) async throws -> Int {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        var rows: [ClipManifestRow] = []
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for s in sessions {
            guard let file = s.mediaFile else { continue }
            let asset = AVURLAsset(url:root.appendingPathComponent("Media").appendingPathComponent(file))
            guard let track = try await asset.loadTracks(withMediaType:.audio).first else { continue }
            for event in s.events where event.state == .confirmed && event.label != .unsure {
                let reader = try AVAssetReader(asset:asset)
                let start = max(0,event.start-0.15), end = min(s.duration,event.end+0.15)
                reader.timeRange = CMTimeRange(start:CMTime(seconds:start,preferredTimescale:16000),end:CMTime(seconds:end,preferredTimescale:16000))
                let output = AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:16000,AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsNonInterleaved:false,AVLinearPCMIsBigEndianKey:false])
                reader.add(output); guard reader.startReading() else { throw reader.error ?? DataError.media("Clip decoding failed.") }
                var pcm = Data()
                while let sample = output.copyNextSampleBuffer() {
                    guard let b = CMSampleBufferGetDataBuffer(sample) else { continue }
                    let size = CMBlockBufferGetDataLength(b)
                    var bytes = [UInt8](repeating:0,count:size)
                    let rc = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(b,atOffset:0,dataLength:size,destination:$0.baseAddress!) }
                    guard rc == kCMBlockBufferNoErr else { throw DataError.media("Cannot read clip audio.") }; pcm.append(contentsOf:bytes)
                }
                guard reader.status == .completed else { throw reader.error ?? DataError.media("Clip export failed.") }
                let name = "\(s.id.uuidString)_\(event.id.uuidString).wav"
                var wav = Data()
                func ascii(_ text: String) { wav.append(text.data(using:.ascii)!) }
                func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of:&x) { wav.append(contentsOf:$0) } }
                func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of:&x) { wav.append(contentsOf:$0) } }
                ascii("RIFF"); u32(UInt32(pcm.count+36)); ascii("WAVEfmt "); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16); ascii("data"); u32(UInt32(pcm.count)); wav.append(pcm)
                try wav.write(to:directory.appendingPathComponent(name),options:.atomic)
                let label: String
                switch event.label { case .pause: label = "ordinary_pause"; case .repetition: label = "repetition"; case .prolongation: label = "prolongation"; case .block: label = "possible_block"; case .unsure: label = "unsure" }
                let clipSamples: [Float] = pcm.withUnsafeBytes { bytes in
                    (0..<min(48000,bytes.count/2)).map { Float(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:$0*2,as:Int16.self)))/32768 }
                }
                let clipFeatures = ClipFeatureEncoder.encode(AudioFeatureExtractor().extract(clipSamples))
                rows.append(ClipManifestRow(path:name,group:s.id.uuidString,session_id:s.id.uuidString,event_id:event.id.uuidString,label:label,start_s:start,end_s:end,source:event.source.rawValue,detector_version:event.detectorVersion,granularity_s:event.granularity,features:clipFeatures))
            }
        }
        let text = try rows.map { String(data:try encoder.encode($0),encoding:.utf8)! }.joined(separator:"\n")
        try (text+"\n").write(to:directory.appendingPathComponent("manifest.jsonl"),atomically:true,encoding:.utf8)
        return rows.count
    }
}
