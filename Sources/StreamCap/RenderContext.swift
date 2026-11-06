import CoreImage
import CoreVideo
import Foundation

/// A `CIContext` plus a size-matched `CVPixelBufferPool`.
///
/// Both the live camera compositor and the post-recording renderer push a CoreImage
/// graph into a pixel buffer once per frame, and both need the same thing from the
/// allocator: a fresh `CVPixelBuffer` that does not cost a multi-megabyte IOSurface
/// allocation 24–60 times a second. This is that logic in one place rather than two.
///
/// Not thread-safe. Each owner keeps its own instance on its own serial queue.
final class RenderContext {
    let ciContext: CIContext
    /// Made once rather than per frame.
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var pool: CVPixelBufferPool?
    private var poolSize: (width: Int, height: Int)?

    init() {
        ciContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
    }

    /// Drops the pool so a new output size never reuses buffers cut for the old one.
    func reset() {
        pool = nil
        poolSize = nil
    }

    /// A pooled BGRA buffer of the requested size.
    ///
    /// Allocating fresh every frame is the difference between steady and sawtooth
    /// memory use over a long recording or a long render.
    func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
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
            // A floor, not a ceiling — the pool still grows if the encoder holds more.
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

    /// Renders `image` into a pooled buffer of the given size.
    func render(_ image: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard let output = makeBuffer(width: width, height: height) else { return nil }
        ciContext.render(
            image,
            to: output,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        return output
    }
}

extension CIImage {
    /// ScreenCaptureKit buffers sometimes carry a non-zero extent origin, which throws
    /// off every subsequent transform if it is not normalised away first.
    func matchedExtentToOriginZero() -> CIImage {
        let extent = extent
        if extent.origin == .zero { return self }
        return transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
    }
}
