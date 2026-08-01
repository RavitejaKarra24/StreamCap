import AppKit
import CoreImage
import CoreVideo
import Foundation

/// Software picture-in-picture: draws a shaped camera tile onto each screen frame.
/// Avoids ScreenCaptureKit picking up window chrome around a transparent overlay.
///
/// The compositor is owned by `ScreenRecorder` and used only from its serial video queue.
final class FrameCompositor {
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    private struct TileAssetKey: Equatable {
        let shape: CameraShape
        let width: Int
        let height: Int
    }

    private struct TileAssets {
        let mask: CIImage
        let ring: CIImage
    }

    private var cachedAssetKey: TileAssetKey?
    private var cachedAssets: TileAssets?

    private var pool: CVPixelBufferPool?
    private var poolSize: (width: Int, height: Int)?

    struct TileLayout: Sendable {
        var shape: CameraShape
        /// Tile size in **points** (width × height; may be non-square for Rectangle).
        var sizeInPoints: CGSize
        /// Bottom-left of the tile relative to the captured content's bottom-left,
        /// in points (AppKit space, which shares `CIImage`'s y-up convention).
        var originInPoints: CGPoint
        var mirror: Bool
        /// Size of the captured content in points — the display for display capture,
        /// the window's frame for window capture.
        var contentPointSize: CGSize
    }

    /// Drops cached tile artwork and the buffer pool between recordings so a new
    /// output size never reuses buffers cut for the previous one.
    func reset() {
        cachedAssetKey = nil
        cachedAssets = nil
        pool = nil
        poolSize = nil
    }

    func composite(
        screen: CVPixelBuffer,
        camera: CVPixelBuffer?,
        layout: TileLayout?
    ) -> CVPixelBuffer {
        guard let camera, let layout,
              layout.sizeInPoints.width > 1,
              layout.sizeInPoints.height > 1
        else { return screen }

        let screenW = CVPixelBufferGetWidth(screen)
        let screenH = CVPixelBufferGetHeight(screen)
        guard screenW > 0, screenH > 0 else { return screen }

        // CIImage from CVPixelBuffer uses bottom-left origin — same as AppKit.
        let sx = CGFloat(screenW) / max(layout.contentPointSize.width, 1)
        let sy = CGFloat(screenH) / max(layout.contentPointSize.height, 1)
        let scale = (sx + sy) * 0.5

        // The tile keeps its full geometry even when it hangs off the captured content.
        // Shrinking it to the visible intersection would squash a circle into a partial
        // ellipse instead of clipping it — which is the normal case in window capture,
        // where the floating tile usually only partly overlaps the recorded window.
        // The final `ciContext.render(bounds:)` does the clipping.
        let tileRect = CGRect(
            x: layout.originInPoints.x * sx,
            y: layout.originInPoints.y * sy,
            width: layout.sizeInPoints.width * scale,
            height: layout.sizeInPoints.height * scale
        ).integral

        let frameRect = CGRect(x: 0, y: 0, width: screenW, height: screenH)
        let visible = tileRect.intersection(frameRect)
        guard tileRect.width > 2, tileRect.height > 2,
              visible.width > 2, visible.height > 2
        else { return screen }

        // Normalize origins — ScreenCaptureKit buffers sometimes have non-zero extent.origin.
        let screenImage = CIImage(cvPixelBuffer: screen).matchedExtentToOriginZero()
        var cam = CIImage(cvPixelBuffer: camera).matchedExtentToOriginZero()
        let camExtent = cam.extent
        guard camExtent.width > 1, camExtent.height > 1 else { return screen }

        // Rectangle keeps native ratio: aspect-fit. Other shapes: aspect-fill then crop.
        let fillScale: CGFloat
        if layout.shape == .rectangle {
            fillScale = min(tileRect.width / camExtent.width, tileRect.height / camExtent.height)
        } else {
            fillScale = max(tileRect.width / camExtent.width, tileRect.height / camExtent.height)
        }
        cam = cam.transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale))

        if layout.mirror {
            let extent = cam.extent
            cam = cam.transformed(
                by: CGAffineTransform(translationX: extent.midX, y: extent.midY)
                    .scaledBy(x: -1, y: 1)
                    .translatedBy(x: -extent.midX, y: -extent.midY)
            )
        }

        // Center into the tile rect.
        let extent = cam.extent
        if layout.shape == .rectangle {
            // Fit centered; letterbox area stays transparent (screen shows through).
            cam = cam.transformed(by: CGAffineTransform(
                translationX: tileRect.midX - extent.midX,
                y: tileRect.midY - extent.midY
            ))
        } else {
            let crop = CGRect(
                x: extent.midX - tileRect.width / 2,
                y: extent.midY - tileRect.height / 2,
                width: tileRect.width,
                height: tileRect.height
            )
            cam = cam
                .cropped(to: crop)
                .transformed(by: CGAffineTransform(
                    translationX: tileRect.minX - crop.minX,
                    y: tileRect.minY - crop.minY
                ))
        }

        let assets = tileAssets(shape: layout.shape, size: tileRect.size)
        let mask = assets.mask.transformed(by: CGAffineTransform(
            translationX: tileRect.minX,
            y: tileRect.minY
        ))
        let transparentTile = CIImage.empty().cropped(to: tileRect)
        let maskedCamera = cam.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: transparentTile,
            kCIInputMaskImageKey: mask,
        ])
        let ring = assets.ring.transformed(by: CGAffineTransform(
            translationX: tileRect.minX,
            y: tileRect.minY
        ))
        let composed = ring.composited(over: maskedCamera.composited(over: screenImage))

        guard let output = makeOutputBuffer(width: screenW, height: screenH) else { return screen }

        ciContext.render(
            composed,
            to: output,
            bounds: CGRect(x: 0, y: 0, width: screenW, height: screenH),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return output
    }

    /// Allocating a fresh `CVPixelBuffer` for every frame means a multi-megabyte
    /// IOSurface allocation 24–60 times a second. A pool recycles them instead, which is
    /// the difference between steady and sawtooth memory use during a long recording.
    private func makeOutputBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if poolSize?.width != width || poolSize?.height != height {
            pool = nil
            poolSize = nil
            var created: CVPixelBufferPool?
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            // Keep a few buffers alive between frames so steady-state recording does no
            // allocation at all. (This is a floor, not a ceiling — the pool still grows
            // if the encoder holds on to more than this.)
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 3
            ]
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                attributes as CFDictionary,
                &created
            ) == kCVReturnSuccess, let created else {
                return nil
            }
            pool = created
            poolSize = (width, height)
        }

        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }

    private func tileAssets(shape: CameraShape, size: CGSize) -> TileAssets {
        let key = TileAssetKey(
            shape: shape,
            width: max(Int(size.width), 1),
            height: max(Int(size.height), 1)
        )
        if key == cachedAssetKey, let cachedAssets {
            return cachedAssets
        }

        let rect = CGRect(x: 0, y: 0, width: key.width, height: key.height)
        let mask = render(size: rect.size) { context in
            context.setFillColor(NSColor.white.cgColor)
            context.addPath(path(shape: shape, rect: rect))
            context.fillPath()
        }
        let ring = render(size: rect.size) { context in
            let line = max(2.0, min(rect.width, rect.height) * 0.012)
            let inset = rect.insetBy(dx: line / 2, dy: line / 2)
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            context.setLineWidth(line)
            context.addPath(path(shape: shape, rect: inset))
            context.strokePath()
        }
        let assets = TileAssets(mask: mask, ring: ring)
        cachedAssetKey = key
        cachedAssets = assets
        return assets
    }

    private func path(shape: CameraShape, rect: CGRect) -> CGPath {
        switch shape {
        case .circle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .rounded:
            let radius = min(28, min(rect.width, rect.height) * 0.18)
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .square:
            return CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        case .rectangle:
            let radius = min(16, min(rect.width, rect.height) * 0.08)
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
    }

    private func render(size: CGSize, draw: (CGContext) -> Void) -> CIImage {
        let width = max(Int(size.width), 1)
        let height = max(Int(size.height), 1)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CIImage.empty()
        }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setShouldAntialias(true)
        draw(context)
        guard let image = context.makeImage() else { return CIImage.empty() }
        return CIImage(cgImage: image)
    }
}

private extension CIImage {
    func matchedExtentToOriginZero() -> CIImage {
        let extent = extent
        if extent.origin == .zero { return self }
        return transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
    }
}
