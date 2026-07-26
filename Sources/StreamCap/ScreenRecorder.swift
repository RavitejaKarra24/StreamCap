import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

struct RecorderConfiguration: @unchecked Sendable {
    var display: SCDisplay
    var excludeWindowIDs: Set<CGWindowID>
    var includeWindowIDs: Set<CGWindowID>
    var capturesSystemAudio: Bool
    var fps: Int
    var quality: CaptureQuality
    var showsCursor: Bool
    var systemGain: Float
    var micGain: Float
    var selectedMicID: String?
    var outputURL: URL
    var compositeCamera: Bool
    var cameraFrameProvider: (() -> CVPixelBuffer?)?
    var tileLayoutProvider: (() -> FrameCompositor.TileLayout?)?
}

enum ScreenRecorderError: LocalizedError {
    case noDisplay
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display available to capture."
        case .writerFailed(let message): return "Could not start the video writer: \(message)"
        }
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

    private let micRing = PCMRingBuffer(capacity: 48_000 * 4)
    private lazy var micCapture = MicCapture(ring: micRing)
    private let compositor = FrameCompositor()

    private var sessionStarted = false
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
    private var wantsMic = true

    private var micOnlyTimer: DispatchSourceTimer?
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
    var onStarted: (() -> Void)?
    var onStopped: ((URL?) -> Void)?
    var onAudioLevel: (@Sendable (AudioMeterSource, AudioLevelSample) -> Void)?
    var onMixedAudioClipping: (@Sendable () -> Void)?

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
    }

    func start(config: RecorderConfiguration) async throws {
        _ = await stopInternal(finishWriter: false)

        outputURL = config.outputURL
        systemGain = max(0, config.systemGain)
        micGain = max(0, config.micGain)
        capturesSystemAudio = config.capturesSystemAudio
        // Keep the selected mic open even when gain starts at zero so live gain
        // changes can unmute it during the recording.
        wantsMic = config.selectedMicID != nil
        micCapture.gain = 1
        sessionStarted = false
        firstSampleTime = nil
        syncQueue.sync {
            self.isPaused = false
            self.pauseStartedAtHostTime = nil
            self.accumulatedPauseDuration = .zero
            self.resumeSourceCutoff = nil
            self.mediaGeneration &+= 1
        }
        audioFramesWritten = 0
        audioSampleCount = 0
        lastSystemLevelEmission = 0
        lastMixClippingEmission = 0
        stopMicOnlyTimer()
        micRing.reset()
        compositeCamera = config.compositeCamera
        cameraFrameProvider = config.cameraFrameProvider
        tileLayoutProvider = config.tileLayoutProvider

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == config.display.displayID }) ?? content.displays.first else {
            throw ScreenRecorderError.noDisplay
        }

        let excludeWindows = content.windows.filter { config.excludeWindowIDs.contains(CGWindowID($0.windowID)) }
        let filter = SCContentFilter(display: display, excludingWindows: excludeWindows)

        let native = DisplayEnumerator.nativePixelSize(for: display)
        let output = config.quality.outputSize(nativeWidth: native.width, nativeHeight: native.height)
        let width = output.width
        let height = output.height
        NSLog(
            "StreamCap: capture quality=%@ native=%dx%d output=%dx%d",
            config.quality.rawValue,
            native.width,
            native.height,
            width,
            height
        )

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = width
        streamConfig.height = height
        streamConfig.scalesToFit = false
        // A shallow queue limits work backlog and keeps thermals predictable under load.
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = config.showsCursor
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.fps, 15)))
        streamConfig.capturesAudio = config.capturesSystemAudio
        if #available(macOS 14.2, *) {
            streamConfig.excludesCurrentProcessAudio = true
        }
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2

        try prepareWriter(url: config.outputURL, width: width, height: height, fps: config.fps)

        activeMicName = ""
        micCapture.onLevel = { [weak self] sample in
            self?.onAudioLevel?(.microphone, sample)
        }
        if wantsMic {
            do {
                try micCapture.start(deviceID: config.selectedMicID)
                activeMicName = micCapture.activeDeviceName
                NSLog("StreamCap: using mic '%@'", activeMicName)
            } catch {
                NSLog("StreamCap: microphone start failed: \(error.localizedDescription)")
                // Surface to UI — don't fail the whole recording (system audio may still work).
                await MainActor.run {
                    self.onError?(error)
                }
            }
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if config.capturesSystemAudio {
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

        // Mic-only (or backup) clock when system audio isn't driving the writer.
        if !config.capturesSystemAudio, wantsMic {
            startMicOnlyTimer()
        }

        NSLog(
            "StreamCap: recording started systemAudio=%d mic=%d",
            config.capturesSystemAudio ? 1 : 0,
            wantsMic ? 1 : 0
        )
        await MainActor.run { self.onStarted?() }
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
        let currentStream = stream
        stream = nil
        micCapture.stop()

        if let currentStream {
            try? await currentStream.stopCapture()
        }

        let finishedURL: URL? = syncQueue.sync {
            guard finishWriter, let writer else {
                clearWriter()
                return nil
            }

            NSLog("StreamCap: finishing writer audioSamples=\(self.audioSampleCount)")

            if writer.status == .writing {
                videoInput?.markAsFinished()
                audioInput?.markAsFinished()
                let semaphore = DispatchSemaphore(value: 0)
                var ok = false
                writer.finishWriting {
                    ok = writer.status == .completed
                    if !ok {
                        NSLog("StreamCap: finishWriting failed \(writer.error?.localizedDescription ?? "?")")
                    }
                    semaphore.signal()
                }
                _ = semaphore.wait(timeout: .now() + 15)
                let url = ok ? outputURL : nil
                clearWriter()
                return url
            } else {
                if writer.status == .failed {
                    NSLog("StreamCap: writer failed \(writer.error?.localizedDescription ?? "?")")
                    try? FileManager.default.removeItem(at: writer.outputURL)
                }
                clearWriter()
                return nil
            }
        }

        await MainActor.run { self.onStopped?(finishedURL) }
        return finishedURL
    }

    private func clearWriter() {
        writer = nil
        videoInput = nil
        audioInput = nil
        pixelAdaptor = nil
        sessionStarted = false
    }

    private func prepareWriter(url: URL, width: Int, height: Int, fps: Int) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: width * height * 6,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ] as [String: Any],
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
            guard isRecording, !isPaused, sessionStarted, let firstSampleTime else { return nil }
            let presentationTime = CMTimeAdd(
                firstSampleTime,
                CMTime(value: audioFramesWritten, timescale: CMTimeScale(audioSampleRate))
            )
            return MicOnlyTicket(
                presentationTime: presentationTime,
                generation: mediaGeneration,
                micGain: micGain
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
                  let writer = self.writer, writer.status == .writing,
                  let input = self.videoInput,
                  let adaptor = self.pixelAdaptor,
                  input.isReadyForMoreMediaData
            else { return }
            self.startSessionIfNeeded(at: ticket.presentationTime)
            guard self.sessionStarted else { return }
            _ = adaptor.append(outputBuffer, withPresentationTime: ticket.presentationTime)
        }
    }

    // MARK: - System audio callback → mix + write (primary path)

    private func handleSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let ticket = mediaTicket(for: sourcePTS) else { return }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        guard var system = decodeSystemAudioInterleavedStereo(sampleBuffer) else {
            NSLog("StreamCap: failed to decode system audio buffer")
            return
        }
        emitSystemLevelIfNeeded(samples: system)

        // Pull matching mic frames (already 48 kHz mono).
        var mic = [Float](repeating: 0, count: frameCount)
        mic.withUnsafeMutableBufferPointer { ptr in
            if let base = ptr.baseAddress {
                _ = micRing.read(into: base, count: frameCount)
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
        micOnlyTimer = timer
        timer.resume()
    }

    private func stopMicOnlyTimer() {
        micOnlyTimer?.cancel()
        micOnlyTimer = nil
    }

    private func writeMicOnlyChunk() {
        guard let ticket = micOnlyTicket() else { return }

        let frames = micOnlyFrames
        let ch = audioChannels
        var mic = [Float](repeating: 0, count: frames)
        mic.withUnsafeMutableBufferPointer { ptr in
            if let base = ptr.baseAddress {
                _ = micRing.read(into: base, count: frames)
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
                  let writer = self.writer, writer.status == .writing,
                  let input = self.audioInput
            else { return }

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
        case .microphone:
            break
        @unknown default:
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

@inline(__always)
private func clampAudio(_ x: Float) -> Float {
    if x > 1 { return 1 }
    if x < -1 { return -1 }
    return x
}

enum DisplayEnumerator {
    static func loadDisplays() async throws -> [DisplayChoice] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays.enumerated().map { index, display in
            let name: String
            if #available(macOS 14.0, *), let ns = matchingScreen(for: display) {
                name = ns.localizedName
            } else {
                name = "Display \(index + 1)"
            }
            let pixels = nativePixelSize(for: display)
            return DisplayChoice(
                id: display.displayID,
                name: name,
                width: pixels.width,
                height: pixels.height,
                scDisplay: display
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

    private static func matchingScreen(for display: SCDisplay) -> NSScreen? {
        NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })
    }
}
