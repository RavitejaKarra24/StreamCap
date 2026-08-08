import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// What ScreenCaptureKit points at. `SCDisplay` and `SCWindow` are not `Sendable`,
/// which is why the enclosing configuration is `@unchecked Sendable`.
enum CaptureTarget: @unchecked Sendable {
    case display(SCDisplay)
    case window(SCWindow)
    /// A rectangle on `SCDisplay`. `sourceRect` is in points relative to that display's
    /// top-left corner, which is the space `SCStreamConfiguration.sourceRect` uses.
    case region(SCDisplay, sourceRect: CGRect)
}

struct RecorderConfiguration: @unchecked Sendable {
    var target: CaptureTarget
    var excludeWindowIDs: Set<CGWindowID>
    var capturesSystemAudio: Bool
    var fps: Int
    var quality: CaptureQuality
    var codec: VideoCodecOption
    var showsCursor: Bool
    var systemGain: Float
    var micGain: Float
    var selectedMicID: String?
    var reducesMicNoise: Bool
    var cancelsEcho: Bool
    var outputURL: URL
    var compositeCamera: Bool
    var cameraFrameProvider: (() -> CVPixelBuffer?)?
    var tileLayoutProvider: (() -> FrameCompositor.TileLayout?)?
}

enum ScreenRecorderError: LocalizedError {
    case noDisplay
    case windowUnavailable
    case writerFailed(String)
    /// Opening the chosen input failed. Recording continues without it, so the UI
    /// treats this as a warning instead of a fatal error — matching on a message
    /// string to decide that was fragile.
    case microphoneUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display available to capture."
        case .windowUnavailable: return "That window is no longer open."
        case .writerFailed(let message): return "Could not start the video writer: \(message)"
        case .microphoneUnavailable(let message): return message
        }
    }

    /// Whether the recording can keep running after this error.
    var isRecoverable: Bool {
        if case .microphoneUnavailable = self { return true }
        return false
    }
}

/// ScreenCaptureKit video + system audio, mic mixed in, AVAssetWriter MP4.
///
/// Audio strategy (reliable):
/// - **System audio ON**: write on each SCStream audio callback (system + mic mix).
/// - **System audio OFF**: 10 ms timer writes mic-only (or silence).
/// Never gate the whole audio track on mic priming — that produced video-only files.
final class ScreenRecorder: NSObject, @unchecked Sendable {
    private let syncQueue = DispatchQueue(label: "com.streamcap.recorder.sync")
    private let audioQueue = DispatchQueue(label: "com.streamcap.recorder.audio")
    private let videoQueue = DispatchQueue(label: "com.streamcap.recorder.video")

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    /// Opening a Bluetooth input blocks for a few hundred milliseconds. Doing that on a
    /// Swift concurrency thread stalls an entire cooperative pool slot, so mic startup
    /// gets its own thread.
    private let micStartQueue = DispatchQueue(label: "com.streamcap.recorder.mic-start")

    private let micRing = PCMRingBuffer(capacity: 48_000 * 4)
    private lazy var micCapture = MicCapture(ring: micRing)
    /// Confined to `audioQueue`: both the system-audio callback that feeds it a
    /// reference and the two paths that pull microphone frames run there.
    private let echoCanceller = EchoCanceller()
    private let compositor = FrameCompositor()

    private var sessionStarted = false
    private var didReportWriterFailure = false
    private var isRecording = false
    private var isPaused = false
    private var pauseStartedAtHostTime: CMTime?
    private var accumulatedPauseDuration: CMTime = .zero
    private var resumeSourceCutoff: CMTime?
    private var mediaGeneration: UInt64 = 0
    private var firstSampleTime: CMTime?
    private var systemGain: Float = 1
    private var micGain: Float = 1
    private var capturesSystemAudio = true
    private var cancelsEcho = false
    private var wantsMic = true

    /// Timer handles are touched from `start`/`stopInternal` (a Task thread) and from
    /// the stall watchdog (`audioQueue`), so they get their own lock rather than
    /// riding on `syncQueue`, which the audio callbacks already enter.
    private let timerLock = NSLock()
    private var micOnlyTimer: DispatchSourceTimer?
    private var audioStallWatchdog: DispatchSourceTimer?

    /// Set once the SCStream audio callback has been abandoned as the audio clock.
    /// From then on system buffers only feed the level meter.
    private var usesSyntheticAudioClock = false
    private var didReceiveSystemAudio = false
    /// Where the synthetic (mic-only) audio clock starts. Never `firstSampleTime` by
    /// assumption: the session is normally opened by the first *video* frame, which
    /// lands before the first audio buffer, so anchoring there would emit timestamps
    /// behind audio already written and `AVAssetWriterInput.append` would reject them.
    private var syntheticClockOrigin: CMTime?
    private var audioFramesWritten: Int64 = 0
    private var audioSampleCount: Int64 = 0
    private var lastSystemLevelEmission: TimeInterval = 0
    private var lastMixClippingEmission: TimeInterval = 0

    private let audioSampleRate: Double = 48_000
    private let audioChannels = 2
    private let micOnlyFrames = 480 // 10 ms

    private var compositeCamera = false
    private var cameraFrameProvider: (() -> CVPixelBuffer?)?
    private var tileLayoutProvider: (() -> FrameCompositor.TileLayout?)?

    var onError: ((Error) -> Void)?
    var onAudioLevel: (@Sendable (AudioMeterSource, AudioLevelSample) -> Void)?
    var onMixedAudioClipping: (@Sendable () -> Void)?
    /// Fired once if `AVAssetWriter` fails mid-recording (a full disk is the usual
    /// cause). Without this the UI keeps showing a running timer over a dead writer.
    var onWriterFailure: (@Sendable (String) -> Void)?

    /// Last successfully opened mic display name (for UI status).
    private(set) var activeMicName: String = ""
    private var outputURL: URL?

    private struct MediaTicket {
        let presentationTime: CMTime
        let generation: UInt64
        let systemGain: Float
        let micGain: Float
    }

    private struct MicOnlyTicket {
        let presentationTime: CMTime
        let generation: UInt64
        let micGain: Float
        let cancelsEcho: Bool
    }

    /// What the system-audio callback is allowed to do with a buffer, read in one hop
    /// onto `syncQueue`. The three answers are independent: the tap can be running
    /// purely to feed the echo canceller, and it can be feeding it while a different
    /// clock owns the writer.
    private struct AudioRoute {
        let mixesSystemAudio: Bool
        let cancelsEcho: Bool
        let usesSyntheticClock: Bool
    }

    func start(config: RecorderConfiguration) async throws {
        _ = await stopInternal(finishWriter: false)

        outputURL = config.outputURL
        // Keep the selected mic open even when gain starts at zero so live gain
        // changes can unmute it during the recording.
        wantsMic = config.selectedMicID != nil
        micCapture.gain = 1
        micCapture.reducesNoise = config.reducesMicNoise

        // With no microphone there is no echo to cancel, and the reference tap below
        // would be captured for nothing.
        let wantsEchoCancellation = config.cancelsEcho && wantsMic && echoCanceller != nil

        // All of this is read by the capture callbacks, so reset it under the same
        // queue they use. A sample handler dispatched before `stopCapture()` returned
        // can still be in flight here.
        syncQueue.sync {
            self.systemGain = max(0, config.systemGain)
            self.micGain = max(0, config.micGain)
            self.capturesSystemAudio = config.capturesSystemAudio
            self.cancelsEcho = wantsEchoCancellation
            self.sessionStarted = false
            self.didReportWriterFailure = false
            self.firstSampleTime = nil
            self.isPaused = false
            self.pauseStartedAtHostTime = nil
            self.accumulatedPauseDuration = .zero
            self.resumeSourceCutoff = nil
            self.mediaGeneration &+= 1
            self.audioFramesWritten = 0
            self.audioSampleCount = 0
            self.lastSystemLevelEmission = 0
            self.lastMixClippingEmission = 0
            self.usesSyntheticAudioClock = false
            self.didReceiveSystemAudio = false
            self.syntheticClockOrigin = nil
            self.compositeCamera = config.compositeCamera
            self.cameraFrameProvider = config.cameraFrameProvider
            self.tileLayoutProvider = config.tileLayoutProvider
        }
        stopMicOnlyTimer()
        stopAudioStallWatchdog()
        micRing.reset()
        // Both of these document themselves as single-queue state; honour that rather
        // than relying on `stopCapture()` having drained every handler.
        videoQueue.sync { compositor.reset() }
        audioQueue.sync { echoCanceller?.reset() }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)

        let filter: SCContentFilter
        let native: (width: Int, height: Int)
        let scalesToFit: Bool
        /// Set only for region capture; `nil` leaves the stream on the whole filter.
        var sourceRect: CGRect?
        switch config.target {
        case .display(let requested):
            guard let display = content.displays.first(where: { $0.displayID == requested.displayID })
                ?? content.displays.first
            else {
                throw ScreenRecorderError.noDisplay
            }
            let excludeWindows = content.windows.filter {
                config.excludeWindowIDs.contains(CGWindowID($0.windowID))
            }
            filter = SCContentFilter(display: display, excludingWindows: excludeWindows)
            native = DisplayEnumerator.nativePixelSize(for: display)
            // The stream size already matches the display aspect, so scaling would only
            // introduce resampling error.
            scalesToFit = false

        case .region(let requested, let rect):
            // A region is a display capture with a crop, not its own filter kind, so the
            // window exclusions matter here exactly as much as they do for a display.
            guard let display = content.displays.first(where: { $0.displayID == requested.displayID })
                ?? content.displays.first
            else {
                throw ScreenRecorderError.noDisplay
            }
            let excludeWindows = content.windows.filter {
                config.excludeWindowIDs.contains(CGWindowID($0.windowID))
            }
            filter = SCContentFilter(display: display, excludingWindows: excludeWindows)
            // `sourceRect` is in points; the encoder is sized in pixels. `display.frame`
            // is already Core Graphics space, so it can be passed through unconverted.
            let scale = DisplayEnumerator.backingScale(containingCoreGraphicsRect: display.frame)
            native = (
                max(Int((rect.width * scale).rounded()), 2),
                max(Int((rect.height * scale).rounded()), 2)
            )
            sourceRect = rect
            // The output is derived from this rect, so its aspect ratio already matches
            // and letterboxing would only add bars.
            scalesToFit = false

        case .window(let requested):
            guard let window = content.windows.first(where: { $0.windowID == requested.windowID }) else {
                throw ScreenRecorderError.windowUnavailable
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            native = WindowEnumerator.nativePixelSize(for: window)
            // A window can be resized mid-recording while the output stays fixed;
            // letterboxing it beats cropping the user's content away.
            scalesToFit = true
        }

        let output = config.quality.outputSize(nativeWidth: native.width, nativeHeight: native.height)
        let width = output.width
        let height = output.height
        NSLog(
            "StreamCap: capture quality=%@ codec=%@ native=%dx%d output=%dx%d",
            config.quality.rawValue,
            config.codec.rawValue,
            native.width,
            native.height,
            width,
            height
        )

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = width
        streamConfig.height = height
        streamConfig.scalesToFit = scalesToFit
        if let sourceRect {
            // Crop to the drawn region. `destinationRect` is deliberately left unset:
            // its default fills the whole width × height, which is what we want because
            // both were computed from this rect and share its aspect ratio. Setting it
            // explicitly would mean mixing points (source) with pixels (output) and
            // getting a half-size image on any Retina display.
            streamConfig.sourceRect = sourceRect
        }
        // A shallow queue limits work backlog and keeps thermals predictable under load.
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = config.showsCursor
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.fps, 15)))
        // Echo cancellation needs to know what the speakers are playing, and this tap is
        // the only place that signal exists. When the user has system audio switched off
        // it is captured purely as a cancellation reference: `handleSystemAudio` returns
        // before it can reach the mix or the writer.
        let capturesAudioTap = config.capturesSystemAudio || wantsEchoCancellation
        streamConfig.capturesAudio = capturesAudioTap
        if #available(macOS 14.2, *) {
            streamConfig.excludesCurrentProcessAudio = true
        }
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2

        try prepareWriter(
            url: config.outputURL,
            width: width,
            height: height,
            fps: config.fps,
            codec: config.codec
        )

        activeMicName = ""
        micCapture.onLevel = { [weak self] sample in
            self?.onAudioLevel?(.microphone, sample)
        }
        if wantsMic {
            if let error = await startMicrophone(deviceID: config.selectedMicID) {
                NSLog("StreamCap: microphone start failed: \(error.localizedDescription)")
                // Surface to UI — don't fail the whole recording (system audio may still work).
                let wrapped = ScreenRecorderError.microphoneUnavailable(error.localizedDescription)
                await MainActor.run {
                    self.onError?(wrapped)
                }
            } else {
                activeMicName = micCapture.activeDeviceName
                NSLog("StreamCap: using mic '%@'", activeMicName)
            }
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if capturesAudioTap {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
            try await stream.startCapture()
        } catch {
            micCapture.stop()
            try? await stream.stopCapture()
            syncQueue.sync {
                self.writer?.cancelWriting()
                if let outputURL = self.outputURL {
                    try? FileManager.default.removeItem(at: outputURL)
                }
                self.clearWriter()
            }
            throw error
        }
        self.stream = stream
        syncQueue.sync {
            self.isRecording = true
            self.mediaGeneration &+= 1
        }

        // Mic-only clock when system audio isn't driving the writer.
        if config.capturesSystemAudio {
            startAudioStallWatchdog()
        } else {
            startMicOnlyTimer()
        }

        NSLog(
            "StreamCap: recording started systemAudio=%d mic=%d echoCancellation=%d",
            config.capturesSystemAudio ? 1 : 0,
            wantsMic ? 1 : 0,
            wantsEchoCancellation ? 1 : 0
        )
    }

    /// Runs the blocking `MicCapture.start` off the cooperative thread pool.
    /// Returns the failure, or `nil` on success.
    private func startMicrophone(deviceID: String?) async -> Error? {
        await withCheckedContinuation { continuation in
            micStartQueue.async { [micCapture] in
                do {
                    try micCapture.start(deviceID: deviceID)
                    continuation.resume(returning: nil)
                } catch {
                    continuation.resume(returning: error)
                }
            }
        }
    }

    func stop() async -> URL? {
        await stopInternal(finishWriter: true)
    }

    func updateGains(system: Float, mic: Float) {
        syncQueue.async {
            self.systemGain = max(0, system)
            self.micGain = max(0, mic)
        }
    }

    func pause() -> TimeInterval? {
        let boundary: CMTime? = syncQueue.sync {
            guard isRecording, !isPaused else { return nil }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
            isPaused = true
            pauseStartedAtHostTime = hostTime
            mediaGeneration &+= 1
            return hostTime
        }
        if boundary != nil {
            micCapture.setPaused(true)
            micRing.reset()
            audioQueue.async { self.echoCanceller?.reset() }
        }
        return boundary.map(CMTimeGetSeconds)
    }

    func resume() -> TimeInterval? {
        let boundary: CMTime? = syncQueue.sync {
            guard isRecording, isPaused, let pauseStartedAtHostTime else { return nil }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
            let pauseDuration = CMTimeSubtract(hostTime, pauseStartedAtHostTime)
            if CMTimeCompare(pauseDuration, .zero) > 0 {
                accumulatedPauseDuration = CMTimeAdd(accumulatedPauseDuration, pauseDuration)
            }
            self.pauseStartedAtHostTime = nil
            resumeSourceCutoff = hostTime
            mediaGeneration &+= 1
            isPaused = false
            return hostTime
        }
        if boundary != nil {
            micCapture.setPaused(false)
            micRing.reset()
            audioQueue.async { self.echoCanceller?.reset() }
        }
        return boundary.map(CMTimeGetSeconds)
    }

    private func stopInternal(finishWriter: Bool) async -> URL? {
        syncQueue.sync {
            self.isRecording = false
            self.isPaused = false
            self.pauseStartedAtHostTime = nil
            self.resumeSourceCutoff = nil
            self.mediaGeneration &+= 1
        }
        micCapture.setPaused(false)
        stopMicOnlyTimer()
        stopAudioStallWatchdog()
        let currentStream = stream
        stream = nil
        await stopMicrophone()

        if let currentStream {
            try? await currentStream.stopCapture()
        }

        // Decide what to finish while holding the queue, but never block it on the
        // writer: `finishWriting` can take seconds, and pending appends need the queue.
        enum FinishPlan {
            case finish(AVAssetWriter, URL?)
            /// The writer already failed, but fragments up to the failure are on disk.
            case salvage(URL?)
            case discard
        }

        let plan: FinishPlan = syncQueue.sync {
            guard finishWriter, let writer else {
                clearWriter()
                return .discard
            }

            NSLog("StreamCap: finishing writer audioSamples=\(self.audioSampleCount)")

            guard writer.status == .writing else {
                if writer.status == .failed {
                    NSLog("StreamCap: writer failed \(writer.error?.localizedDescription ?? "?")")
                    // With `movieFragmentInterval` set, everything up to the last
                    // fragment is already on disk and playable. Deleting it would throw
                    // away the recording the fragments exist to preserve — so only bin
                    // the file when nothing was ever written to it.
                    if !sessionStarted {
                        try? FileManager.default.removeItem(at: writer.outputURL)
                        clearWriter()
                        return .discard
                    }
                    let salvaged = outputURL
                    clearWriter()
                    return .salvage(salvaged)
                }
                clearWriter()
                return .discard
            }

            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            let url = outputURL
            clearWriter()
            return .finish(writer, url)
        }

        switch plan {
        case .discard:
            return nil
        case .salvage(let url):
            // Report only what actually landed; a fragmented file with no readable
            // duration is worse than admitting the recording was lost.
            guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
            NSLog("StreamCap: salvaged partial recording at %@", url.lastPathComponent)
            return url
        case .finish:
            break
        }
        guard case .finish(let writer, let url) = plan else { return nil }

        // `AVAssetWriter` is not `Sendable`, but by this point every append path has been
        // shut off (`isRecording` is false and the generation has advanced), so this
        // instance is reachable from exactly one place: here.
        let box = UncheckedBox(writer)
        let completed = await withCheckedContinuation { continuation in
            box.value.finishWriting {
                let ok = box.value.status == .completed
                if !ok {
                    NSLog("StreamCap: finishWriting failed \(box.value.error?.localizedDescription ?? "?")")
                }
                continuation.resume(returning: ok)
            }
        }
        return completed ? url : nil
    }

    /// `AVCaptureSession.stopRunning` and the Core Audio default-input restore both
    /// block; keep them off the cooperative thread pool.
    private func stopMicrophone() async {
        await withCheckedContinuation { continuation in
            micStartQueue.async { [micCapture] in
                micCapture.stop()
                continuation.resume()
            }
        }
    }

    private func clearWriter() {
        writer = nil
        videoInput = nil
        audioInput = nil
        pixelAdaptor = nil
        sessionStarted = false
    }

    private func prepareWriter(
        url: URL,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodecOption
    ) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Without periodic fragments the moov atom is only written at the end, so a crash
        // or forced quit leaves an unplayable file. Fragments cap that loss at a few seconds.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = true

        let bitRate = Int(Double(width * height) * codec.bitsPerPixel)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
        ]
        let codecType: AVVideoCodecType
        switch codec {
        case .h264:
            codecType = .h264
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        case .hevc:
            codecType = .hevc
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        // Use AAC with explicit layout. AVAssetWriter drops the track if zero samples arrive.
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioSampleRate,
            AVNumberOfChannelsKey: audioChannels,
            AVEncoderBitRateKey: 192_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw ScreenRecorderError.writerFailed("Inputs rejected by AVAssetWriter.")
        }
        writer.add(videoInput)
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw ScreenRecorderError.writerFailed(writer.error?.localizedDescription ?? "Unknown writer error")
        }

        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        self.pixelAdaptor = adaptor
    }

    private func mediaTicket(for sourceTime: CMTime) -> MediaTicket? {
        syncQueue.sync {
            guard isRecording, !isPaused, sourceTime.isValid, sourceTime.isNumeric else {
                return nil
            }
            if let resumeSourceCutoff, CMTimeCompare(sourceTime, resumeSourceCutoff) < 0 {
                return nil
            }
            return MediaTicket(
                presentationTime: CMTimeSubtract(sourceTime, accumulatedPauseDuration),
                generation: mediaGeneration,
                systemGain: systemGain,
                micGain: micGain
            )
        }
    }

    private func micOnlyTicket() -> MicOnlyTicket? {
        syncQueue.sync {
            guard isRecording, !isPaused, sessionStarted else { return nil }
            guard let origin = syntheticClockOrigin ?? firstSampleTime else { return nil }
            let presentationTime = CMTimeAdd(
                origin,
                CMTime(value: audioFramesWritten, timescale: CMTimeScale(audioSampleRate))
            )
            return MicOnlyTicket(
                presentationTime: presentationTime,
                generation: mediaGeneration,
                micGain: micGain,
                cancelsEcho: cancelsEcho
            )
        }
    }

    /// Must be called on `syncQueue`.
    private func startSessionIfNeeded(at time: CMTime) {
        guard !sessionStarted, let writer, writer.status == .writing else { return }
        writer.startSession(atSourceTime: time)
        sessionStarted = true
        firstSampleTime = time
        NSLog("StreamCap: writer session started at %.3f", CMTimeGetSeconds(time))
    }

    // MARK: - Video

    private func appendVideo(sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let ticket = mediaTicket(for: sourcePTS) else { return }

        let outputBuffer: CVPixelBuffer
        if compositeCamera {
            let cam = cameraFrameProvider?()
            let layout = tileLayoutProvider?()
            outputBuffer = compositor.composite(screen: pixelBuffer, camera: cam, layout: layout)
        } else {
            outputBuffer = pixelBuffer
        }

        syncQueue.async {
            guard self.isRecording,
                  !self.isPaused,
                  ticket.generation == self.mediaGeneration,
                  let writer = self.writer
            else { return }
            guard writer.status == .writing else {
                self.reportWriterFailureIfNeeded(writer)
                return
            }
            guard let input = self.videoInput,
                  let adaptor = self.pixelAdaptor,
                  input.isReadyForMoreMediaData
            else { return }
            self.startSessionIfNeeded(at: ticket.presentationTime)
            guard self.sessionStarted else { return }
            if !adaptor.append(outputBuffer, withPresentationTime: ticket.presentationTime) {
                self.reportWriterFailureIfNeeded(writer)
            }
        }
    }

    /// Must be called on `syncQueue`.
    private func reportWriterFailureIfNeeded(_ writer: AVAssetWriter) {
        guard writer.status == .failed, !didReportWriterFailure else { return }
        didReportWriterFailure = true
        let message = writer.error?.localizedDescription ?? "The recording could not be written."
        NSLog("StreamCap: writer failed mid-recording — %@", message)
        onWriterFailure?(message)
    }

    // MARK: - System audio callback → mix + write (primary path)

    private func handleSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Taken before anything else so buffers this recording should not see — paused,
        // or from before a resume — never reach the canceller either. Feeding it audio
        // the microphone stream skipped would slide the two feeds out of alignment.
        guard let ticket = mediaTicket(for: sourcePTS) else { return }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        guard var system = decodeSystemAudioInterleavedStereo(sampleBuffer) else {
            NSLog("StreamCap: failed to decode system audio buffer")
            return
        }

        let route: AudioRoute = syncQueue.sync {
            didReceiveSystemAudio = true
            return AudioRoute(
                mixesSystemAudio: capturesSystemAudio,
                cancelsEcho: cancelsEcho,
                usesSyntheticClock: usesSyntheticAudioClock
            )
        }

        // The reference goes in before the microphone block it belongs to is processed:
        // what the speakers are playing now is the echo the microphone will pick up a
        // few tens of milliseconds from now.
        if route.cancelsEcho {
            echoCanceller?.pushReference(interleaved: system, channels: audioChannels, frameCount: frameCount)
        }

        // With system audio switched off this callback exists only to supply that
        // reference — the mic-only timer owns the mix and the clock.
        guard route.mixesSystemAudio else { return }
        emitSystemLevelIfNeeded(samples: system)

        // Once the synthetic clock has taken over, the mic-only timer owns the audio
        // timeline. Writing here too would interleave two clocks and corrupt the track.
        guard !route.usesSyntheticClock else { return }

        // Pull matching mic frames (already 48 kHz mono).
        var mic = [Float](repeating: 0, count: frameCount)
        mic.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = micRing.read(into: base, count: frameCount)
            if route.cancelsEcho {
                echoCanceller?.process(mic: base, count: frameCount)
            }
        }

        let sGain = ticket.systemGain
        let mGain = ticket.micGain
        let ch = audioChannels

        // Ensure stereo interleaved length.
        if system.count < frameCount * ch {
            system.append(contentsOf: repeatElement(Float(0), count: frameCount * ch - system.count))
        }

        var mixed = [Float](repeating: 0, count: frameCount * ch)
        var mixClipped = false
        for f in 0..<frameCount {
            let m = mic[f] * mGain
            for c in 0..<ch {
                let idx = f * ch + c
                let combined = system[idx] * sGain + m
                mixClipped = mixClipped || abs(combined) > 1
                mixed[idx] = clampAudio(combined)
            }
        }
        if mixClipped {
            emitMixClippingIfNeeded()
        }

        guard let out = makeFloatSampleBuffer(
            interleaved: mixed,
            channels: ch,
            sampleRate: audioSampleRate,
            frameCount: frameCount,
            presentationTime: ticket.presentationTime
        ) else { return }

        appendAudioSample(
            out,
            frames: frameCount,
            generation: ticket.generation,
            sessionStartTime: ticket.presentationTime,
            advancesSyntheticClock: false
        )
    }

    private func emitMixClippingIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMixClippingEmission >= 0.2 else { return }
        lastMixClippingEmission = now
        onMixedAudioClipping?()
    }

    private func emitSystemLevelIfNeeded(samples: [Float]) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSystemLevelEmission >= 0.1, !samples.isEmpty else { return }
        lastSystemLevelEmission = now

        var sumOfSquares: Float = 0
        var peak: Float = 0
        for sample in samples {
            let amplitude = abs(sample)
            sumOfSquares += amplitude * amplitude
            peak = max(peak, amplitude)
        }
        let rms = sqrt(sumOfSquares / Float(samples.count))
        onAudioLevel?(.system, AudioLevelSample(rms: rms, peak: peak))
    }

    // MARK: - Mic-only timer

    private func startMicOnlyTimer() {
        stopMicOnlyTimer()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.writeMicOnlyChunk()
        }
        // Publish only if the recording is still live: `stopInternal` may have run
        // between the stall check and here, and a timer installed after that would tick
        // forever. Read the flag before taking `timerLock` so the two are never nested.
        let stillRecording = syncQueue.sync { isRecording }
        guard stillRecording else {
            timer.cancel()
            return
        }
        timerLock.lock()
        micOnlyTimer = timer
        timerLock.unlock()
        timer.resume()
    }

    private func stopMicOnlyTimer() {
        timerLock.lock()
        let timer = micOnlyTimer
        micOnlyTimer = nil
        timerLock.unlock()
        timer?.cancel()
    }

    /// Guards against the one failure that produces a completely silent recording:
    /// system audio was requested, is the thing driving the audio track, and never
    /// delivers a single buffer. The mic-only clock then takes over so the file still
    /// has narration — and, failing that, silence, which at least plays.
    ///
    /// Deliberately scoped to "never arrived" rather than "went quiet for a while".
    /// Swapping clocks mid-stream would have to splice two timelines that were never
    /// aligned, and a transient gap is already surfaced to the user as "no signal";
    /// trading a visible warning for a possible timestamp collision is a bad deal.
    private func startAudioStallWatchdog() {
        stopAudioStallWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(1), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.checkForAudioStall()
        }
        timerLock.lock()
        audioStallWatchdog = timer
        timerLock.unlock()
        timer.resume()
    }

    private func stopAudioStallWatchdog() {
        timerLock.lock()
        let timer = audioStallWatchdog
        audioStallWatchdog = nil
        timerLock.unlock()
        timer?.cancel()
    }

    private func checkForAudioStall() {
        let shouldFallBack: Bool = syncQueue.sync {
            guard isRecording, !isPaused, !usesSyntheticAudioClock, sessionStarted else { return false }
            guard !didReceiveSystemAudio else {
                // Audio is flowing; this watchdog has nothing left to protect against.
                return false
            }
            usesSyntheticAudioClock = true
            // No system buffer was ever written, so the session's own start time is the
            // only thing on the audio timeline and is a safe anchor.
            syntheticClockOrigin = firstSampleTime
            audioFramesWritten = 0
            return true
        }
        guard shouldFallBack else { return }

        NSLog("StreamCap: system audio never started — falling back to the microphone clock")
        stopAudioStallWatchdog()
        // Started even with no microphone: the timer then writes silence, and an audio
        // track with silence in it is a file that plays. A track with no samples at all
        // makes `finishWriting` fail and loses the recording.
        startMicOnlyTimer()
    }

    private func writeMicOnlyChunk() {
        guard let ticket = micOnlyTicket() else { return }

        let frames = micOnlyFrames
        let ch = audioChannels
        var mic = [Float](repeating: 0, count: frames)
        mic.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = micRing.read(into: base, count: frames)
            if ticket.cancelsEcho {
                echoCanceller?.process(mic: base, count: frames)
            }
        }

        var mixed = [Float](repeating: 0, count: frames * ch)
        for f in 0..<frames {
            let s = clampAudio(mic[f] * ticket.micGain)
            for c in 0..<ch {
                mixed[f * ch + c] = s
            }
        }

        guard let out = makeFloatSampleBuffer(
            interleaved: mixed,
            channels: ch,
            sampleRate: audioSampleRate,
            frameCount: frames,
            presentationTime: ticket.presentationTime
        ) else { return }

        appendAudioSample(
            out,
            frames: frames,
            generation: ticket.generation,
            sessionStartTime: nil,
            advancesSyntheticClock: true
        )
    }

    @discardableResult
    private func appendAudioSample(
        _ sample: CMSampleBuffer,
        frames: Int,
        generation: UInt64,
        sessionStartTime: CMTime?,
        advancesSyntheticClock: Bool
    ) -> Bool {
        var ok = false
        syncQueue.sync {
            guard self.isRecording,
                  !self.isPaused,
                  generation == self.mediaGeneration,
                  let writer = self.writer
            else { return }
            guard writer.status == .writing else {
                self.reportWriterFailureIfNeeded(writer)
                return
            }
            guard let input = self.audioInput else { return }

            if let sessionStartTime {
                self.startSessionIfNeeded(at: sessionStartTime)
            }
            guard self.sessionStarted, input.isReadyForMoreMediaData else {
                // Drop rather than block the capture callback.
                return
            }

            ok = input.append(sample)
            if ok {
                self.audioSampleCount += Int64(frames)
                if advancesSyntheticClock {
                    self.audioFramesWritten += Int64(frames)
                }
            } else {
                NSLog("StreamCap: audio append failed writer=\(writer.status.rawValue) err=\(writer.error?.localizedDescription ?? "-")")
                self.reportWriterFailureIfNeeded(writer)
            }
        }
        return ok
    }

    // MARK: - Decode / encode helpers

    private func decodeSystemAudioInterleavedStereo(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return nil }

        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isSignedInt = asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let outChannels = audioChannels

        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeNeeded > 0 else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: abl,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        var out = [Float](repeating: 0, count: frameCount * outChannels)

        if isNonInterleaved {
            for frame in 0..<frameCount {
                for ch in 0..<outChannels {
                    let srcCh = min(ch, max(channels - 1, 0), max(buffers.count - 1, 0))
                    let sample: Float
                    if isFloat, let data = buffers[srcCh].mData?.assumingMemoryBound(to: Float.self) {
                        sample = data[frame]
                    } else if isSignedInt, let data = buffers[srcCh].mData?.assumingMemoryBound(to: Int16.self) {
                        sample = Float(data[frame]) / Float(Int16.max)
                    } else {
                        sample = 0
                    }
                    out[frame * outChannels + ch] = sample
                }
            }
        } else if let data = buffers.first?.mData {
            if isFloat {
                let ptr = data.assumingMemoryBound(to: Float.self)
                for frame in 0..<frameCount {
                    for ch in 0..<outChannels {
                        let srcCh = min(ch, max(channels - 1, 0))
                        out[frame * outChannels + ch] = ptr[frame * max(channels, 1) + srcCh]
                    }
                }
            } else if isSignedInt {
                let ptr = data.assumingMemoryBound(to: Int16.self)
                for frame in 0..<frameCount {
                    for ch in 0..<outChannels {
                        let srcCh = min(ch, max(channels - 1, 0))
                        out[frame * outChannels + ch] = Float(ptr[frame * max(channels, 1) + srcCh]) / Float(Int16.max)
                    }
                }
            }
        }
        return out
    }

    private func makeFloatSampleBuffer(
        interleaved: [Float],
        channels: Int,
        sampleRate: Float64,
        frameCount: Int,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
            mReserved: 0
        )

        var formatDescription: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        ) == noErr, let formatDescription else { return nil }

        let dataSize = interleaved.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }

        interleaved.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = CMBlockBufferReplaceDataBytes(
                    with: base,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: dataSize
                )
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }
}

extension ScreenRecorder: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            appendVideo(sampleBuffer: sampleBuffer)
        case .audio:
            handleSystemAudio(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        syncQueue.sync {
            self.isRecording = false
            self.isPaused = false
            self.mediaGeneration &+= 1
        }
        Task { @MainActor in
            self.onError?(error)
        }
    }
}

/// Carries a non-`Sendable` value across a concurrency boundary where the caller has
/// established, by other means, that only one thread can reach it.
private final class UncheckedBox<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

@inline(__always)
private func clampAudio(_ x: Float) -> Float {
    if x > 1 { return 1 }
    if x < -1 { return -1 }
    return x
}

enum DisplayEnumerator {
    @MainActor
    static func loadDisplays() async throws -> [DisplayChoice] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays.enumerated().map { index, display in
            let name = matchingScreen(for: display)?.localizedName ?? "Display \(index + 1)"
            let pixels = nativePixelSize(for: display)
            return DisplayChoice(
                id: display.displayID,
                name: name,
                width: pixels.width,
                height: pixels.height,
                scDisplay: display,
                appKitFrame: matchingScreen(for: display)?.frame
                    ?? CoordinateSpace.appKitFrame(fromCoreGraphics: display.frame)
            )
        }
    }

    /// Best-effort native pixel dimensions (handles Retina / scaled modes).
    static func nativePixelSize(for display: SCDisplay) -> (width: Int, height: Int) {
        let scW = max(display.width, 2)
        let scH = max(display.height, 2)

        // Prefer NSScreen backing-scale × point frame when it reports a larger pixel grid.
        if let screen = matchingScreen(for: display) {
            let scale = screen.backingScaleFactor
            let scaledW = Int((display.frame.width * scale).rounded())
            let scaledH = Int((display.frame.height * scale).rounded())
            if scaledW >= scW, scaledH >= scH {
                return (scaledW, scaledH)
            }
            // Some APIs invert which is larger — take the max area.
            if scaledW * scaledH > scW * scH {
                return (max(scaledW, 2), max(scaledH, 2))
            }
        }

        // Fallback: if frame points look like a half-res report, try ×2.
        let pointW = max(Int(display.frame.width.rounded()), 1)
        let pointH = max(Int(display.frame.height.rounded()), 1)
        if scW == pointW, scH == pointH, let screen = matchingScreen(for: display) {
            let scale = max(screen.backingScaleFactor, 1)
            return (
                max(Int((CGFloat(scW) * scale).rounded()), 2),
                max(Int((CGFloat(scH) * scale).rounded()), 2)
            )
        }
        return (scW, scH)
    }

    static func matchingScreen(for display: SCDisplay) -> NSScreen? {
        NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })
    }

    /// Backing scale of the display a **Core Graphics** rect sits on.
    ///
    /// Uses CoreGraphics rather than `NSScreen` for two reasons: `SCWindow.frame` is
    /// already in CG's coordinate space, so no conversion can be got wrong; and this is
    /// called from `ScreenRecorder.start`, which is not on the main actor.
    static func backingScale(containingCoreGraphicsRect frame: CGRect) -> CGFloat {
        var displayCount: UInt32 = 0
        guard CGGetDisplaysWithRect(frame, 0, nil, &displayCount) == .success, displayCount > 0 else {
            return fallbackBackingScale()
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetDisplaysWithRect(frame, displayCount, &displays, &displayCount) == .success,
              let display = displays.first,
              let mode = CGDisplayCopyDisplayMode(display)
        else {
            return fallbackBackingScale()
        }
        // Pixel width over point width is exactly the backing scale factor.
        let points = mode.width
        let pixels = mode.pixelWidth
        guard points > 0, pixels > 0 else { return fallbackBackingScale() }
        return CGFloat(pixels) / CGFloat(points)
    }

    private static func fallbackBackingScale() -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }
}

enum WindowEnumerator {
    /// Windows a person would plausibly want to record: on screen, big enough to see,
    /// and belonging to a real app rather than the window server's own furniture.
    @MainActor
    static func loadWindows() async throws -> [WindowChoice] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows
            .filter { window in
                guard window.isOnScreen else { return false }
                guard window.frame.width >= 120, window.frame.height >= 120 else { return false }
                let owner = window.owningApplication?.applicationName ?? ""
                guard !owner.isEmpty else { return false }
                // The app's own control panel and camera tile are never useful targets.
                return window.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier
            }
            .sorted { lhs, rhs in
                let lhsApp = lhs.owningApplication?.applicationName ?? ""
                let rhsApp = rhs.owningApplication?.applicationName ?? ""
                if lhsApp != rhsApp { return lhsApp.localizedCaseInsensitiveCompare(rhsApp) == .orderedAscending }
                return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
            }
            .map { window in
                let pixels = nativePixelSize(for: window)
                return WindowChoice(
                    id: window.windowID,
                    title: window.title ?? "",
                    appName: window.owningApplication?.applicationName ?? "Unknown app",
                    width: pixels.width,
                    height: pixels.height,
                    scWindow: window,
                    appKitFrame: CoordinateSpace.appKitFrame(fromCoreGraphics: window.frame)
                )
            }
    }

    static func nativePixelSize(for window: SCWindow) -> (width: Int, height: Int) {
        // `SCWindow.frame` is in Core Graphics space — pass it through unconverted.
        let scale = DisplayEnumerator.backingScale(containingCoreGraphicsRect: window.frame)
        return (
            max(Int((window.frame.width * scale).rounded()), 2),
            max(Int((window.frame.height * scale).rounded()), 2)
        )
    }
}
