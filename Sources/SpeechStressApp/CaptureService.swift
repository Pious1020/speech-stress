import Foundation
import AVFoundation
import AppKit
import Combine
import SpeechStressCore

final class CaptureService: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    @Published var isRecording = false
    @Published var isPreparing = false
    @Published var elapsed: Double = 0
    @Published var level: Double = 0
    @Published var error: String?
    @Published var microphones: [AVCaptureDevice] = []
    @Published var cameras: [AVCaptureDevice] = []
    var onStarted: ((Date) -> Void)?
    var onFinish: ((URL, Double, String?) -> Void)?
    private let queue = DispatchQueue(label: "speechstress.capture", qos: .userInitiated)
    private var writer: AVAssetWriter?
    private var audioInput: AVAssetWriterInput?
    private var videoInput: AVAssetWriterInput?
    private var audioOutput = AVCaptureAudioDataOutput()
    private var videoOutput = AVCaptureVideoDataOutput()
    private var origin: CMTime?
    private var lastEnd: CMTime?
    private var url: URL?
    private var active = false
    private var finishing = false
    private var lastMeter: Double = -1
    private var observers: [NSObjectProtocol] = []
    override init() {
        super.init(); refreshDevices()
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:nil) { [weak self] note in
                guard let self else { return }
                if name == AVCaptureDevice.wasDisconnectedNotification, let device = note.object as? AVCaptureDevice,
                   !self.session.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).contains(where: { $0.device.uniqueID == device.uniqueID }) { return }
                self.stop(reason:"Capture interrupted or a selected device disconnected. The surviving media was saved.")
            })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    func refreshDevices() {
        microphones = AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone,.external],mediaType:.audio,position:.unspecified).devices
        cameras = AVCaptureDevice.DiscoverySession(deviceTypes:[.builtInWideAngleCamera,.external,.continuityCamera],mediaType:.video,position:.unspecified).devices
        if microphones.isEmpty, let device = AVCaptureDevice.default(for:.audio) { microphones = [device] }
    }
    @MainActor
    func start(microphoneID: String, cameraID: String?, to destination: URL) async throws {
        guard !isRecording && !isPreparing else { return }
        isPreparing = true; error = nil
        do {
            guard await permission(.audio) else { throw DataError.media("Microphone access is denied. Enable Speech & Stress in System Settings → Privacy & Security → Microphone, then try again.") }
            if cameraID != nil, !(await permission(.video)) { throw DataError.media("Camera access is denied. Enable it in System Settings → Privacy & Security → Camera, or turn the camera off for an audio-only session.") }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    do { try self.configure(microphoneID:microphoneID,cameraID:cameraID,to:destination); continuation.resume() }
                    catch { self.session.stopRunning(); continuation.resume(throwing:error) }
                }
            }
            isPreparing = false; isRecording = true; elapsed = 0
        } catch { isPreparing = false; throw error }
    }
    private func permission(_ media: AVMediaType) async -> Bool {
        let state = AVCaptureDevice.authorizationStatus(for:media)
        if state == .authorized { return true }
        if state == .notDetermined { return await AVCaptureDevice.requestAccess(for:media) }
        return false
    }
    private func configure(microphoneID: String, cameraID: String?, to destination: URL) throws {
        session.beginConfiguration()
        var committed = false
        defer { if !committed { session.commitConfiguration() } }
        session.inputs.forEach(session.removeInput); session.outputs.forEach(session.removeOutput)
        guard let mic = AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone,.external],mediaType:.audio,position:.unspecified).devices.first(where: { $0.uniqueID == microphoneID }) ?? AVCaptureDevice.default(for:.audio) else { throw DataError.media("No microphone is available.") }
        guard mic.uniqueID == microphoneID else { throw DataError.media("The selected microphone is unavailable. Refresh devices and choose another.") }
        let micInput = try AVCaptureDeviceInput(device:mic)
        guard session.canAddInput(micInput) else { throw DataError.media("The microphone cannot be connected.") }
        session.addInput(micInput)
        if let cameraID {
            guard let camera = AVCaptureDevice.DiscoverySession(deviceTypes:[.builtInWideAngleCamera,.external,.continuityCamera],mediaType:.video,position:.unspecified).devices.first(where: { $0.uniqueID == cameraID }) else { throw DataError.media("The selected camera is unavailable. Turn camera off or refresh devices.") }
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            let input = try AVCaptureDeviceInput(device:camera)
            guard session.canAddInput(input) else { throw DataError.media("This camera/microphone combination is unsupported.") }; session.addInput(input)
            try camera.lockForConfiguration()
            if camera.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 24 && $0.maxFrameRate >= 24 }) {
                camera.activeVideoMinFrameDuration = CMTime(value:1,timescale:24); camera.activeVideoMaxFrameDuration = CMTime(value:1,timescale:24)
            }
            camera.unlockForConfiguration()
            videoOutput = AVCaptureVideoDataOutput(); videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA]
            guard session.canAddOutput(videoOutput) else { throw DataError.media("Video sample output is unsupported.") }
            session.addOutput(videoOutput); videoOutput.setSampleBufferDelegate(self,queue:queue)
        }
        audioOutput = AVCaptureAudioDataOutput()
        guard session.canAddOutput(audioOutput) else { throw DataError.media("Audio sample output is unsupported with the selected devices.") }
        session.addOutput(audioOutput); audioOutput.setSampleBufferDelegate(self,queue:queue)
        session.commitConfiguration(); committed = true
        let writer = try AVAssetWriter(outputURL:destination,fileType:cameraID == nil ? .m4a : .mov)
        let audioSettings: [String:Any] = [AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:128000]
        guard writer.canApply(outputSettings:audioSettings,forMediaType:.audio) else { throw DataError.media("AAC encoding is unavailable.") }
        let ai = AVAssetWriterInput(mediaType:.audio,outputSettings:audioSettings); ai.expectsMediaDataInRealTime = true
        guard writer.canAdd(ai) else { throw DataError.media("Audio writer cannot be configured.") }; writer.add(ai); audioInput = ai
        videoInput = nil
        if cameraID != nil {
            guard let settings = videoOutput.recommendedVideoSettingsForAssetWriter(writingTo:.mov), writer.canApply(outputSettings:settings,forMediaType:.video) else { throw DataError.media("No supported movie encoding configuration.") }
            let vi = AVAssetWriterInput(mediaType:.video,outputSettings:settings); vi.expectsMediaDataInRealTime = true
            guard writer.canAdd(vi) else { throw DataError.media("Video writer cannot be configured.") }; writer.add(vi); videoInput = vi
        }
        self.writer = writer; self.url = destination; origin = nil; lastEnd = nil; lastMeter = -1; finishing = false; active = true
        session.startRunning()
        guard session.isRunning else { active = false; throw DataError.media("Capture session did not start.") }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, let writer, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if origin == nil {
            guard output === audioOutput else { return }
            guard writer.startWriting() else { stopOnQueue(reason:writer.error?.localizedDescription ?? "Cannot start media writer."); return }
            origin = pts; writer.startSession(atSourceTime:pts)
            let started = Date()
            DispatchQueue.main.async { self.onStarted?(started) }
        }
        guard let origin, pts >= origin else { return }
        let input = output === audioOutput ? audioInput : videoInput
        if input?.isReadyForMoreMediaData == true {
            if input?.append(sampleBuffer) != true { stopOnQueue(reason:writer.error?.localizedDescription ?? "Media write failed."); return }
        } else if output === audioOutput {
            stopOnQueue(reason:"Disk or encoder could not keep up with audio. Surviving media was saved as incomplete."); return
        }
        let seconds = CMTimeGetSeconds(pts-origin)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let sampleEnd = duration.isValid && duration.isNumeric ? pts+duration : pts
        if lastEnd == nil || sampleEnd > lastEnd! { lastEnd = sampleEnd }
        if output === audioOutput, seconds-lastMeter > 0.08 {
            lastMeter = seconds
            var rms = 0.0
            if let data = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var length = 0, pointer: UnsafeMutablePointer<Int8>?
                CMBlockBufferGetDataPointer(data,atOffset:0,lengthAtOffsetOut:nil,totalLengthOut:&length,dataPointerOut:&pointer)
                if let pointer, let format = CMSampleBufferGetFormatDescription(sampleBuffer), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
                    if asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.pointee.mBitsPerChannel == 32 {
                        let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to:Float.self), count = length/4
                        for i in 0..<count { rms += Double(floats[i]*floats[i]) }; rms = sqrt(rms/Double(max(1,count)))
                    } else if asbd.pointee.mBitsPerChannel == 16 {
                        let ints = UnsafeRawPointer(pointer).assumingMemoryBound(to:Int16.self), count = length/2
                        for i in 0..<count { rms += pow(Double(ints[i])/32768,2) }; rms = sqrt(rms/Double(max(1,count)))
                    }
                }
            }
            let meter = min(1,max(0,(20*log10(max(1e-6,rms))+60)/60))
            DispatchQueue.main.async { self.elapsed = seconds; self.level = meter }
        }
        if seconds >= 3600 { stopOnQueue(reason:nil) }
    }
    func stop(reason: String? = nil) { queue.async { self.stopOnQueue(reason:reason) } }
    private func stopOnQueue(reason: String?) {
        guard active, !finishing else { return }; active = false; finishing = true
        guard let writer, let url else { return }
        let duration = origin.flatMap { o in lastEnd.map { max(0, CMTimeGetSeconds($0-o)) } } ?? 0
        if writer.status == .writing {
            audioInput?.markAsFinished(); videoInput?.markAsFinished()
            writer.finishWriting { self.queue.async { self.finish(url:url,duration:duration,reason:reason ?? writer.error?.localizedDescription) } }
        } else {
            writer.cancelWriting(); finish(url:url,duration:duration,reason:reason ?? "No microphone samples arrived. Check the device and permissions.")
        }
    }
    private func finish(url: URL, duration: Double, reason: String?) {
        session.stopRunning(); writer = nil; audioInput = nil; videoInput = nil; finishing = false
        DispatchQueue.main.async {
            self.isRecording = false; self.level = 0; self.elapsed = duration; self.error = reason
            self.onFinish?(url,duration,reason)
        }
    }
}

final class RecordingAppDelegate: NSObject, NSApplicationDelegate {
    static weak var capture: CaptureService?
    static var terminationHandler: (() -> Void)?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.capture?.isRecording == true {
            Self.terminationHandler = { sender.reply(toApplicationShouldTerminate:true) }
            Self.capture?.stop(reason:"App closed during recording. Media was finalized.")
            return .terminateLater
        }
        return .terminateNow
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    final class PreviewView: NSView {
        let preview = AVCaptureVideoPreviewLayer()
        override init(frame: NSRect) { super.init(frame:frame); wantsLayer = true; layer?.addSublayer(preview); preview.videoGravity = .resizeAspectFill }
        required init?(coder: NSCoder) { return nil }
        override func layout() { super.layout(); preview.frame = bounds }
    }
    func makeNSView(context: Context) -> PreviewView { let view = PreviewView(); view.preview.session = session; return view }
    func updateNSView(_ view: PreviewView, context: Context) { view.preview.session = session }
}
import SwiftUI
