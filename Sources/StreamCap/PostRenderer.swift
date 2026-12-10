import AVFoundation
import CoreImage
import CoreMedia
import Foundation

/// Applies post-recording polish: auto-zoom, click ripples, motion blur, background,
/// padding, rounding, shadow, trim, and speed.
///
/// Reads the finished MP4 with `AVAssetReader`, pushes each frame through a CoreImage
/// graph, and writes a second MP4 with `AVAssetWriter`. **The source file is never
/// modified** — a failed or cancelled render costs nothing but time, which matters
/// because the recording itself is the thing that cannot be redone.
///
/// This is the piece that makes effects needing lookahead possible at all: at render
/// time the whole timeline is known, so a zoom can begin easing in before the click
/// that motivates it.
final class PostRenderer: @unchecked Sendable {
    enum RenderError: LocalizedError {
        case noVideoTrack
        case readerFailed(String)
        case writerFailed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "That recording has no video track to polish."
            case .readerFailed(let message): return "Could not read the recording: \(message)"
            case .writerFailed(let message): return "Could not write the polished file: \(message)"
            case .cancelled: return "Polishing was cancelled."
            }
        }
    }

    private let renderContext = RenderContext()
    private let cancelLock = NSLock()
    private var isCancelled = false
    private var onCancel: (() -> Void)?

    func cancel() {
        cancelLock.lock()
        isCancelled = true
        let handler = onCancel
        onCancel = nil
        cancelLock.unlock()
        handler?()
    }

    private func setCancelHandler(_ handler: (() -> Void)?) {
        cancelLock.lock()
        let alreadyCancelled = isCancelled
        onCancel = alreadyCancelled ? nil : handler
        cancelLock.unlock()
        if alreadyCancelled {
            handler?()
        }
    }

    private var cancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return isCancelled
    }

    /// Renders `source` into `destination`.
    ///
    /// `progress` is called on an arbitrary queue with 0…1.
    func render(
        source: URL,
        destination: URL,
        track: CursorTrackFile?,
        settings: PolishSettings,
        codec: VideoCodecOption,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw RenderError.noVideoTrack
        }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first

        let naturalSize = try await videoTrack.load(.naturalSize)
        let nominalRate = try await videoTrack.load(.nominalFrameRate)
        let assetDuration = try await asset.load(.duration)
        let fps = nominalRate > 1 ? Double(nominalRate) : 30

        let width = max(Int(naturalSize.width.rounded()), 2) & ~1
        let height = max(Int(naturalSize.height.rounded()), 2) & ~1

        // Trim is expressed against the source timeline, so it bounds the reader
        // rather than being applied per frame.
        let sourceStart = max(0, settings.trimStart ?? 0)
        let sourceEnd = min(
            settings.trimEnd ?? assetDuration.seconds,
            assetDuration.seconds
        )
        guard sourceEnd > sourceStart + 0.05 else {
            throw RenderError.readerFailed("The trimmed range is empty.")
        }
        let timeRange = CMTimeRange(
            start: CMTime(seconds: sourceStart, preferredTimescale: 600),
            end: CMTime(seconds: sourceEnd, preferredTimescale: 600)
        )
        let speed = max(0.25, min(settings.speed, 4))

        let plan: ZoomPlan
        if settings.autoZoom, let track {
            plan = ZoomPlan.build(
                clicks: track.clicks,
                duration: track.duration,
                scale: settings.zoomStrength
            )
        } else {
            plan = ZoomPlan(segments: [])
        }

        // MARK: Reader

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw RenderError.readerFailed("The video track could not be opened.")
        }
        reader.add(videoOutput)

        // At any speed other than 1 the audio would drift out of sync frame by frame,
        // so the output is left without it — and the track is not decoded at all.
        let keepsAudio = abs(speed - 1) < 0.001
        var audioOutput: AVAssetReaderTrackOutput?
        if keepsAudio, let audioTrack {
            let output = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                ]
            )
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
            }
        }

        // MARK: Writer

        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: codec.outputSettings(
                width: width,
                height: height,
                fps: Int(fps.rounded()),
                // Offline output is written in one piece, so B-frames are safe here.
                allowsFrameReordering: true
            )
        )
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(videoInput) else {
            throw RenderError.writerFailed("The video input was rejected.")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ]
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard reader.startReading() else {
            throw RenderError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        guard writer.startWriting() else {
            throw RenderError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let effects = FrameEffects(
            renderContext: renderContext,
            width: width,
            height: height,
            settings: settings
        )
        let totalDuration = (sourceEnd - sourceStart) / speed
        let clicks = track?.clicks ?? []

        // MARK: Video and audio passes
        //
        // Both tracks are drained at the same time. `AVAssetReader` interleaves them
        // from one file, and reading one to the end before starting the other makes
        // it buffer the whole second track in memory — or stall outright.
        //
        // Audio is passed through untouched apart from trimming and the shift back to
        // zero that goes with it; see `keepsAudio`.
        let failure = FailureBox()
        let group = DispatchGroup()
        let videoQueue = DispatchQueue(label: "com.streamcap.postrender.video")
        let audioQueue = DispatchQueue(label: "com.streamcap.postrender.audio")

        group.enter()
        let videoPass = VideoPass(
            output: videoOutput,
            writer: writer,
            input: videoInput,
            adaptor: adaptor,
            effects: effects
        )
        let audioPass: AudioPass? = if let audioInput, let audioOutput {
            AudioPass(
                output: audioOutput,
                writer: writer,
                input: audioInput,
                offset: timeRange.start
            )
        } else {
            nil
        }
        if audioPass != nil {
            group.enter()
        }

        // Neither pass calls `reader.cancelReading()` while the other may still be
        // calling `copyNextSampleBuffer()`; both just finish and leave `group`, and
        // the caller cancels the reader once `group.wait()` returns.
        @Sendable func finishAudio(_ error: Error? = nil) {
            guard let audioPass, !audioPass.isFinished else { return }
            audioPass.isFinished = true
            if let error {
                failure.record(error)
                videoQueue.async { finishVideo() }
            }
            audioPass.input.markAsFinished()
            group.leave()
        }

        @Sendable func finishVideo(_ error: Error? = nil) {
            guard !videoPass.isFinished else { return }
            videoPass.isFinished = true
            if let error {
                failure.record(error)
                if audioPass != nil {
                    audioQueue.async { finishAudio() }
                }
            }
            videoPass.input.markAsFinished()
            group.leave()
        }

        defer { setCancelHandler(nil) }
        setCancelHandler {
            videoQueue.async { finishVideo(RenderError.cancelled) }
            if audioPass != nil {
                audioQueue.async { finishAudio(RenderError.cancelled) }
            }
        }

        videoPass.input.requestMediaDataWhenReady(on: videoQueue) { [self] in
            if cancelled { return finishVideo(RenderError.cancelled) }
            if failure.error != nil { return finishVideo() }
            if videoPass.writer.status != .writing {
                return finishVideo(RenderError.writerFailed(videoPass.writer.error?.localizedDescription ?? "unknown"))
            }
            while !videoPass.isFinished, videoPass.input.isReadyForMoreMediaData {
                if cancelled { return finishVideo(RenderError.cancelled) }
                if failure.error != nil { return finishVideo() }
                guard let sample = videoPass.output.copyNextSampleBuffer() else { return finishVideo() }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }

                // Presentation time is measured from the trim point, then divided by
                // the speed so the output timeline is the sped-up one. Effects are
                // looked up at the *source* time, because that is the clock the cursor
                // track was recorded against.
                let sourceTime = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                let relativeTime = max(0, sourceTime - sourceStart)
                let outputTime = CMTime(seconds: relativeTime / speed, preferredTimescale: 60_000)
                if let last = videoPass.lastOutputTime, CMTimeCompare(outputTime, last) <= 0 {
                    continue
                }

                let trackTime = relativeTime + sourceStart
                let zoom = plan.state(at: trackTime)
                let rendered = videoPass.effects.apply(
                    to: pixelBuffer,
                    zoomScale: zoom.scale,
                    zoomFocus: zoom.focus,
                    clicks: clicks,
                    time: trackTime
                )
                // A failed append means the writer has failed; every later frame would
                // fail too, so stop decoding instead of churning through the rest.
                guard videoPass.adaptor.append(rendered, withPresentationTime: outputTime) else {
                    return finishVideo(RenderError.writerFailed(videoPass.writer.error?.localizedDescription ?? "unknown"))
                }
                videoPass.lastOutputTime = outputTime

                if totalDuration > 0 {
                    progress(min(1, (relativeTime / speed) / totalDuration))
                }
            }
        }

        if let audioPass {
            audioPass.input.requestMediaDataWhenReady(on: audioQueue) { [self] in
                if cancelled { return finishAudio(RenderError.cancelled) }
                if failure.error != nil { return finishAudio() }
                if audioPass.writer.status != .writing {
                    return finishAudio(RenderError.writerFailed(audioPass.writer.error?.localizedDescription ?? "unknown"))
                }
                while !audioPass.isFinished, audioPass.input.isReadyForMoreMediaData {
                    if cancelled { return finishAudio(RenderError.cancelled) }
                    if failure.error != nil { return finishAudio() }
                    guard let rawSample = audioPass.output.copyNextSampleBuffer() else { return finishAudio() }
                    guard let sample = rawSample.shifted(earlierBy: audioPass.offset) else {
                        return finishAudio(RenderError.readerFailed("Could not adjust audio sample timing."))
                    }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    if let last = audioPass.lastOutputTime, CMTimeCompare(pts, last) <= 0 {
                        continue
                    }
                    guard audioPass.input.append(sample) else {
                        return finishAudio(RenderError.writerFailed(audioPass.writer.error?.localizedDescription ?? "unknown"))
                    }
                    audioPass.lastOutputTime = pts
                }
            }
        }

        await group.wait()

        let readerFailedError: Error? = reader.status == .failed
            ? RenderError.readerFailed(reader.error?.localizedDescription ?? "unknown")
            : nil

        if cancelled || failure.error != nil || readerFailedError != nil {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw cancelled ? RenderError.cancelled : (failure.error ?? readerFailedError!)
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw RenderError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }
        progress(1)
    }
}

// MARK: - Per-frame effects

/// The CoreImage graph applied to each frame. Split out so the renderer above stays
/// about reading and writing, and this stays about pixels.
private final class FrameEffects {
    private let renderContext: RenderContext
    private let width: Int
    private let height: Int
    private let settings: PolishSettings

    private var background: CIImage?
    private var previousFrame: CIImage?

    init(renderContext: RenderContext, width: Int, height: Int, settings: PolishSettings) {
        self.renderContext = renderContext
        self.width = width
        self.height = height
        self.settings = settings
    }

    func apply(
        to pixelBuffer: CVPixelBuffer,
        zoomScale: Double,
        zoomFocus: CGPoint,
        clicks: [CursorTrackFile.Click],
        time: Double
    ) -> CVPixelBuffer {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        var image = CIImage(cvPixelBuffer: pixelBuffer).matchedExtentToOriginZero()

        // 1. Auto-zoom — crop then scale back up to full size.
        if zoomScale > 1.001 {
            let normalized = ZoomPlan.sourceRect(scale: zoomScale, focus: zoomFocus)
            // The track is top-left origin; CIImage is bottom-left. Flip y once here.
            let crop = CGRect(
                x: normalized.minX * CGFloat(width),
                y: (1 - normalized.maxY) * CGFloat(height),
                width: normalized.width * CGFloat(width),
                height: normalized.height * CGFloat(height)
            )
            image = image
                .cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(
                    scaleX: CGFloat(width) / crop.width,
                    y: CGFloat(height) / crop.height
                ))
        }

        // 2. Click ripples, drawn in the zoomed space so they track the content.
        if settings.clickHighlights {
            for click in clicks where time >= click.t && time - click.t < Self.rippleDuration {
                if let ripple = makeRipple(
                    click: click,
                    age: time - click.t,
                    zoomScale: zoomScale,
                    zoomFocus: zoomFocus
                ) {
                    image = ripple.composited(over: image)
                }
            }
        }

        // 3. Motion blur — mix 22% of the previous frame into this one. Cheaper and
        //    steadier than CIMotionBlur, which needs a direction and smears static
        //    content whenever the estimate is wrong; here a still screen blends with
        //    an identical copy of itself and comes out unchanged.
        //
        //    The previous frame is kept *before* blending. Keeping the blended result
        //    instead would chain every frame's graph onto the one before it, so render
        //    cost would grow with every frame of the recording.
        if settings.motionBlur {
            let unblended = image.cropped(to: full)
            if let previousFrame {
                image = unblended.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: previousFrame,
                    kCIInputTimeKey: Self.motionBlurWeight,
                ])
            }
            previousFrame = unblended
        }

        // 4. Padding, rounding, shadow, background — all one composite, and all
        //    skipped entirely when padding is zero because none of them are visible
        //    without a margin to show them in.
        if settings.padding > 0.001 {
            image = inset(image, over: backgroundImage(), in: full)
        } else if settings.background != .none {
            image = image.composited(over: backgroundImage())
        }

        return renderContext.render(image.cropped(to: full), width: width, height: height)
            ?? pixelBuffer
    }

    private static let rippleDuration: Double = 0.45
    /// Share of the previous frame mixed into the current one.
    private static let motionBlurWeight: Double = 0.22

    private func makeRipple(
        click: CursorTrackFile.Click,
        age: Double,
        zoomScale: Double,
        zoomFocus: CGPoint
    ) -> CIImage? {
        // Where the click lands after the zoom crop, in normalised coordinates.
        let source = ZoomPlan.sourceRect(scale: zoomScale, focus: zoomFocus)
        let x = (click.x - source.minX) / source.width
        let y = (click.y - source.minY) / source.height
        guard x >= -0.1, x <= 1.1, y >= -0.1, y <= 1.1 else { return nil }

        let progress = age / Self.rippleDuration
        let maximumRadius = CGFloat(min(width, height)) * 0.06
        let radius = maximumRadius * CGFloat(ZoomPlan.smoothstep(progress))
        let alpha = CGFloat(1 - progress) * 0.55
        guard radius > 1, alpha > 0.01 else { return nil }

        let center = CIVector(
            x: CGFloat(x) * CGFloat(width),
            // Normalised coordinates are top-left origin; CIImage is bottom-left.
            y: (1 - CGFloat(y)) * CGFloat(height)
        )
        // Intersect an inner-to-outer ramp with an outer cutoff mask so the result
        // is a clean hollow ring (transparent both inside the hole and outside the radius).
        let ring = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": center,
            "inputRadius0": max(radius - maximumRadius * 0.18, 0),
            "inputRadius1": radius,
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 0),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: alpha),
        ])?.outputImage

        let outerMask = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": center,
            "inputRadius0": radius,
            "inputRadius1": radius + 1,
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0),
        ])?.outputImage

        guard let ring, let outerMask else { return nil }
        return ring
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: outerMask])
            .cropped(to: CGRect(
                x: center.x - radius - 2,
                y: center.y - radius - 2,
                width: (radius + 2) * 2,
                height: (radius + 2) * 2
            ))
    }

    /// Scales the frame down, rounds its corners, drops a shadow, and lays it on the
    /// background.
    private func inset(_ image: CIImage, over backdrop: CIImage, in full: CGRect) -> CIImage {
        let margin = CGFloat(min(max(settings.padding, 0), 0.25)) * min(full.width, full.height)
        let targetWidth = full.width - margin * 2
        let targetHeight = full.height - margin * 2
        guard targetWidth > 8, targetHeight > 8 else { return image }

        let scale = min(targetWidth / full.width, targetHeight / full.height)
        var content = image
            .cropped(to: full)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let contentExtent = content.extent
        let offset = CGPoint(
            x: full.midX - contentExtent.width / 2,
            y: full.midY - contentExtent.height / 2
        )
        content = content.transformed(by: CGAffineTransform(translationX: offset.x - contentExtent.minX,
                                                            y: offset.y - contentExtent.minY))
        let contentRect = content.extent

        if settings.cornerRadius > 0.5 {
            content = rounded(content, in: contentRect, radius: CGFloat(settings.cornerRadius) * scale)
        }

        var result = content
        if settings.shadow {
            // A blurred black copy of the content silhouette, nudged down. Blurring the
            // rounded content directly keeps the shadow's shape correct for free.
            let silhouette = content
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.45),
                ])
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(6, margin * 0.35)])
                .transformed(by: CGAffineTransform(translationX: 0, y: -margin * 0.18))
            result = content.composited(over: silhouette)
        }

        return result.composited(over: backdrop)
    }

    private func rounded(_ image: CIImage, in rect: CGRect, radius: CGFloat) -> CIImage {
        // CIRoundedRectangleGenerator gives a mask with no CPU drawing involved.
        guard let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: rect),
            "inputRadius": min(radius, min(rect.width, rect.height) / 2),
            "inputColor": CIColor.white,
        ])?.outputImage else {
            return image
        }
        return image.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty().cropped(to: rect),
            kCIInputMaskImageKey: mask,
        ])
    }

    private func backgroundImage() -> CIImage {
        if let background { return background }
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard let colors = settings.background.colors else {
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: full)
            background = black
            return black
        }

        let image: CIImage
        if settings.background.isGradient,
           let gradient = CIFilter(name: "CILinearGradient", parameters: [
               "inputPoint0": CIVector(x: 0, y: CGFloat(height)),
               "inputPoint1": CIVector(x: CGFloat(width), y: 0),
               "inputColor0": colors.0,
               "inputColor1": colors.1,
           ])?.outputImage
        {
            image = gradient.cropped(to: full)
        } else {
            image = CIImage(color: colors.0).cropped(to: full)
        }
        background = image
        return image
    }
}

/// The objects the video pass drives. None of them is `Sendable`, but once the pass
/// starts they are touched only from its serial queue, and the caller waits for it
/// to finish before using the reader or writer again.
private final class VideoPass: @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let effects: FrameEffects
    var lastOutputTime: CMTime?
    var isFinished = false

    init(
        output: AVAssetReaderTrackOutput,
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        effects: FrameEffects
    ) {
        self.output = output
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.effects = effects
    }
}

/// The objects the audio pass drives on its serial queue.
private final class AudioPass: @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let offset: CMTime
    var lastOutputTime: CMTime?
    var isFinished = false

    init(
        output: AVAssetReaderTrackOutput,
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        offset: CMTime
    ) {
        self.output = output
        self.writer = writer
        self.input = input
        self.offset = offset
    }
}

/// The first error either render pass hit. The passes run on separate queues.
private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ error: Error) {
        lock.lock()
        if stored == nil { stored = error }
        lock.unlock()
    }
}

private extension CMSampleBuffer {
    /// A copy presented `offset` earlier, clamped so nothing lands before zero.
    /// Returns `self` when there is nothing to shift, and `nil` if the copy fails.
    func shifted(earlierBy offset: CMTime) -> CMSampleBuffer? {
        guard offset > .zero else { return self }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(self, at: 0, timingInfoOut: &timing) == noErr else {
            return nil
        }
        timing.presentationTimeStamp = max(.zero, timing.presentationTimeStamp - offset)
        timing.decodeTimeStamp = .invalid
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: self,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }
}

private extension DispatchGroup {
    /// Suspends until every `enter` has been balanced by a `leave`.
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            notify(queue: .global()) { continuation.resume() }
        }
    }
}
