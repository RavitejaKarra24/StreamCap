import AppKit
import CoreImage
import CoreVideo
import Foundation

/// Software picture-in-picture: draws a shaped camera tile onto each screen frame.
/// Avoids ScreenCaptureKit picking up window chrome around a transparent overlay.
enum FrameCompositor {
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    struct TileLayout: Sendable {
        var shape: CameraShape
        /// Tile side length in **display points**.
        var sizeInPoints: CGFloat
        /// Bottom-left of the tile in **display points** (AppKit / NSScreen space).
        var originInPoints: CGPoint
        var mirror: Bool
        /// SCDisplay.frame.size (points).
        var displayPointSize: CGSize
    }

    static func composite(
        screen: CVPixelBuffer,
        camera: CVPixelBuffer?,
        layout: TileLayout?
    ) -> CVPixelBuffer {
        guard let camera, let layout, layout.sizeInPoints > 1 else { return screen }

        let screenW = CVPixelBufferGetWidth(screen)
        let screenH = CVPixelBufferGetHeight(screen)
        guard screenW > 0, screenH > 0 else { return screen }

        // CIImage from CVPixelBuffer uses bottom-left origin — same as AppKit.
        let sx = CGFloat(screenW) / max(layout.displayPointSize.width, 1)
        let sy = CGFloat(screenH) / max(layout.displayPointSize.height, 1)
        let tileSide = layout.sizeInPoints * ((sx + sy) * 0.5)

        let tileRect = CGRect(
            x: layout.originInPoints.x * sx,
            y: layout.originInPoints.y * sy,
            width: tileSide,
            height: tileSide
        ).integral.intersection(CGRect(x: 0, y: 0, width: screenW, height: screenH))

        guard tileRect.width > 2, tileRect.height > 2 else { return screen }

        // Normalize origins — ScreenCaptureKit buffers sometimes have non-zero extent.origin.
        let screenImage = CIImage(cvPixelBuffer: screen).matchedExtentToOriginZero()
        var cam = CIImage(cvPixelBuffer: camera).matchedExtentToOriginZero()
        let camExtent = cam.extent
        guard camExtent.width > 1, camExtent.height > 1 else { return screen }

        // Aspect-fill.
        let fillScale = max(tileRect.width / camExtent.width, tileRect.height / camExtent.height)
        cam = cam.transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale))

        if layout.mirror {
            let e = cam.extent
            cam = cam.transformed(
                by: CGAffineTransform(translationX: e.midX, y: e.midY)
                    .scaledBy(x: -1, y: 1)
                    .translatedBy(x: -e.midX, y: -e.midY)
            )
        }

        // Center crop to tile, then translate into place.
        let e = cam.extent
        let crop = CGRect(
            x: e.midX - tileRect.width / 2,
            y: e.midY - tileRect.height / 2,
            width: tileRect.width,
            height: tileRect.height
        )
        cam = cam
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(
                translationX: tileRect.minX - crop.minX,
                y: tileRect.minY - crop.minY
            ))

        // White mask for the chosen shape, in full-frame coordinates.
        let mask = makeShapeMask(shape: layout.shape, tileRect: tileRect, frameSize: CGSize(width: screenW, height: screenH))
        let masked = cam.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty().cropped(to: screenImage.extent),
            kCIInputMaskImageKey: mask,
        ])

        let ring = makeRing(shape: layout.shape, tileRect: tileRect, frameSize: CGSize(width: screenW, height: screenH))
        let composed = ring.composited(over: masked.composited(over: screenImage))

        var out: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            screenW,
            screenH,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            ] as CFDictionary,
            &out
        )
        guard let out else { return screen }

        ciContext.render(
            composed,
            to: out,
            bounds: CGRect(x: 0, y: 0, width: screenW, height: screenH),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return out
    }

    // MARK: - Masks

    private static func makeShapeMask(shape: CameraShape, tileRect: CGRect, frameSize: CGSize) -> CIImage {
        render(frameSize: frameSize) { ctx in
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.addPath(path(shape: shape, rect: tileRect))
            ctx.fillPath()
        }
    }

    private static func makeRing(shape: CameraShape, tileRect: CGRect, frameSize: CGSize) -> CIImage {
        let line = max(2.0, tileRect.width * 0.012)
        let inset = tileRect.insetBy(dx: line / 2, dy: line / 2)
        return render(frameSize: frameSize) { ctx in
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(line)
            ctx.addPath(path(shape: shape, rect: inset))
            ctx.strokePath()
        }
    }

    private static func path(shape: CameraShape, rect: CGRect) -> CGPath {
        switch shape {
        case .circle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .rounded:
            let r = min(28, min(rect.width, rect.height) * 0.18)
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        case .square:
            return CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        }
    }

    private static func render(frameSize: CGSize, draw: (CGContext) -> Void) -> CIImage {
        let w = max(Int(frameSize.width), 1)
        let h = max(Int(frameSize.height), 1)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CIImage.empty()
        }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setShouldAntialias(true)
        draw(ctx)
        guard let image = ctx.makeImage() else { return CIImage.empty() }
        return CIImage(cgImage: image)
    }
}

private extension CIImage {
    func matchedExtentToOriginZero() -> CIImage {
        let e = extent
        if e.origin == .zero { return self }
        return transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
    }
}
