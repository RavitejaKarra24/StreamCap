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
            frameCount,
            nil
        ) else {
            throw ExportError.couldNotCreateFile
        }

        CGImageDestinationSetProperties(file, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: height)
        // Without these the generator snaps to the nearest keyframe, which on a
        // recording with a 2-second keyframe interval means a slideshow.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let times = (0..<frameCount).map { index in
            CMTime(seconds: Double(index) / Double(options.fps), preferredTimescale: 600)
        }

        var written = 0
        for (index, time) in times.enumerated() {
            if Task.isCancelled {
                throw ExportError.cancelled
            }
            // A frame that cannot be generated is skipped rather than aborting the
            // export: one dropped frame is far better than no GIF.
            guard let image = try? await generator.image(at: time).image else { continue }
            CGImageDestinationAddImage(file, image, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay],
            ] as CFDictionary)
            written += 1
            progress(Double(index + 1) / Double(frameCount))
        }

        guard written > 0, CGImageDestinationFinalize(file) else {
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.couldNotCreateFile
        }
        return written
    }
}
