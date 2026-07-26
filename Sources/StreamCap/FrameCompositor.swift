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

    struct TileLayout: Sendable {
        var shape: CameraShape
        /// Tile size in **display points** (width × height; may be non-square for Rectangle).
        var sizeInPoints: CGSize
        /// Bottom-left of the tile in **display points** (AppKit / NSScreen space).
        var originInPoints: CGPoint
        var mirror: Bool
        /// SCDisplay.frame.size (points).
        var displayPointSize: CGSize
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
        let sx = CGFloat(screenW) / max(layout.displayPointSize.width, 1)
        let sy = CGFloat(screenH) / max(layout.displayPointSize.height, 1)
        let scale = (sx + sy) * 0.5

        let tileRect = CGRect(
            x: layout.originInPoints.x * sx,
            y: layout.originInPoints.y * sy,
            width: layout.sizeInPoints.width * scale,
            height: layout.sizeInPoints.height * scale
        ).integral.intersection(CGRect(x: 0, y: 0, width: screenW, height: screenH))

        guard tileRect.width > 2, tileRect.height > 2 else { return screen }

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

        var output: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            screenW,
            screenH,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            ] as CFDictionary,
            &output
        )
        guard let output else { return screen }

        ciContext.render(
            composed,
            to: output,
            bounds: CGRect(x: 0, y: 0, width: screenW, height: screenH),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return output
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
