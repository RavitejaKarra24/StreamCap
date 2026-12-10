import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns a recording into an animated GIF.
///
/// GIF is a bad video format and a good README format: it autoplays inline on GitHub,
/// in issues, and in chat, where an MP4 shows a play button or nothing at all. That is
/// the whole reason this exists, and it shapes the defaults — small, short, and heavily
/// decimated, because a faithful GIF of a 1080p screen recording is enormous.
enum GIFExporter {
    enum ExportError: LocalizedError {
        case noVideoTrack
        case couldNotCreateFile
        case cancelled

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "That recording has no video track."
            case .couldNotCreateFile: return "Could not create the GIF file."
            case .cancelled: return "GIF export was cancelled."
            }
        }
    }

    struct Options: Equatable, Sendable {
        /// GIF stores frame delays in hundredths of a second, so rates that do not
        /// divide 100 cleanly drift. 10, 20, and 25 fps are exact.
        var fps: Int = 10
        /// Cap on the long edge, in pixels.
        var maxLongEdge: Int = 640
        /// Seconds. GIFs get impractical fast; past this the file is a download, not
        /// something that plays inline.
        var maxDuration: Double = 30

        static let `default` = Options()
    }

    /// Writes `source` to `destination` as a GIF.
    ///
    /// - Returns: the number of frames written.
    @discardableResult
    static func export(
        source: URL,
        destination: URL,
        options: Options = .default,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Int {
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let duration = min(try await asset.load(.duration).seconds, options.maxDuration)
        guard duration > 0, naturalSize.width > 1, naturalSize.height > 1 else {
            throw ExportError.noVideoTrack
        }

        let longEdge = max(naturalSize.width, naturalSize.height)
        let scale = longEdge > CGFloat(options.maxLongEdge)
            ? CGFloat(options.maxLongEdge) / longEdge
            : 1
        let width = max(Int((naturalSize.width * scale).rounded()), 1)
        let height = max(Int((naturalSize.height * scale).rounded()), 1)

        let frameCount = max(Int(duration * Double(options.fps)), 1)
        // Hundredths of a second, which is the only unit GIF understands.
        let delay = Double(Int((100.0 / Double(options.fps)).rounded())) / 100.0

        try? FileManager.default.removeItem(at: destination)
        guard let file = CGImageDestinationCreateWithURL(
            destination as CFURL,
            UTType.gif.identifier as CFString,
            // An upper bound: slots with no new source frame are folded into the
            // frame before them.
            frameCount,
            nil
        ) else {
            throw ExportError.couldNotCreateFile
        }

        CGImageDestinationSetProperties(file, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)

        // Decode the file once, front to back. Asking an image generator for each
        // frame by time makes it seek and decode forward from the nearest keyframe
        // every time, which is most of what a GIF export used to spend its time on.
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        let output = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ExportError.noVideoTrack }
        reader.add(output)
        guard reader.startReading() else { throw ExportError.noVideoTrack }

        let context = CIContext(options: [.cacheIntermediates: false])
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // Frames are drawn into an opaque bitmap. Handed images that carry an alpha
        // channel, ImageIO stores every GIF frame whole instead of only what changed
        // since the last one, and the file comes out more than ten times larger.
        guard let bitmap = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let pixels = bitmap.data else {
            throw ExportError.couldNotCreateFile
        }
        func scaledImage(_ buffer: CVPixelBuffer) -> CGImage? {
            let image = CIImage(cvPixelBuffer: buffer)
                .matchedExtentToOriginZero()
                .applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale,
                    kCIInputAspectRatioKey: 1,
                ])
            context.render(
                image,
                toBitmap: pixels,
                rowBytes: bitmap.bytesPerRow,
                bounds: bounds,
                format: .RGBA8,
                colorSpace: colorSpace
            )
            // `makeImage` snapshots the bitmap, so reusing it for the next frame is safe.
            return bitmap.makeImage()
        }

        // A GIF frame occupies a slot `1 / fps` long and shows the newest source frame
        // at or before the slot's start. A screen recording only has frames where the
        // screen changed, so a slot with nothing new does not get an image of its own:
        // the frame before it is simply held longer. That keeps a GIF of a mostly
        // still screen small.
        var written = 0
        var candidate: (buffer: CVPixelBuffer, slot: Int)?
        var held: (image: CGImage, slot: Int)?

        func add(_ image: CGImage, slots: Int) {
            CGImageDestinationAddImage(file, image, [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFUnclampedDelayTime: delay * Double(max(slots, 1)),
                ],
            ] as CFDictionary)
            written += 1
        }

        /// The candidate is the last source frame for its slot; turn it into the next
        /// GIF frame and write out the one it replaces.
        func commitCandidate() {
            guard let current = candidate else { return }
            candidate = nil
            // A frame that cannot be converted is skipped rather than aborting the
            // export: one dropped frame is far better than no GIF.
            guard let image = scaledImage(current.buffer) else { return }
            if let previous = held {
                add(previous.image, slots: current.slot - previous.slot)
            }
            held = (image, current.slot)
        }

        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: destination)
                throw ExportError.cancelled
            }
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = max(0, CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            let slot = Int((time * Double(options.fps) - 1e-6).rounded(.up))
            guard slot < frameCount else { break }
            if let current = candidate, slot > current.slot {
                commitCandidate()
            }
            candidate = (buffer, max(slot, 0))
            progress(min(1, time / duration))
        }
        if reader.status == .failed {
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.couldNotCreateFile
        }
        reader.cancelReading()
        commitCandidate()
        if let last = held {
            add(last.image, slots: frameCount - last.slot)
        }

        guard written > 0, CGImageDestinationFinalize(file) else {
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.couldNotCreateFile
        }
        return written
    }
}
