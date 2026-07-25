import AppKit
import AVFoundation
import QuartzCore

/// Floating camera tile. Pure AppKit + CALayer (no SwiftUI) so macOS cannot
/// paint a square "glass"/shadow plate behind the circle.
@MainActor
final class CameraOverlayController: ObservableObject {
    @Published var isVisible = false
    @Published var shape: CameraShape = .circle
    @Published var tileSize: CGFloat = 220
    @Published var mirror = true

    private var panel: CameraTilePanel?
    private weak var cameraManager: CameraManager?
    /// Latest geometry readable from the video queue without hopping to MainActor.
    nonisolated(unsafe) private let geometry = TileGeometryBox()

    func attach(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
    }

    func show() {
        guard let cameraManager else { return }
        if panel == nil {
            panel = CameraTilePanel()
            positionDefault()
        }
        applyChrome()
        panel?.orderFrontRegardless()
        isVisible = true
        if !cameraManager.isRunning {
            cameraManager.start()
        }
        panel?.bind(session: cameraManager.session)
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    func sync() {
        guard isVisible else { return }
        applyChrome()
        if let cameraManager {
            panel?.bind(session: cameraManager.session)
        }
    }

    var overlayWindowNumber: Int? {
        panel?.windowNumber
    }

    /// Current tile geometry in the panel's screen coordinate space (AppKit points, bottom-left origin).
    var tileFrameInScreenPoints: CGRect? {
        panel?.frame ?? geometry.currentFrame
    }

    /// Thread-safe snapshot for the recorder's video callback.
    nonisolated func layoutSnapshot(displayOrigin: CGPoint, displayPointSize: CGSize) -> FrameCompositor.TileLayout {
        geometry.layout(displayOrigin: displayOrigin, displayPointSize: displayPointSize)
    }

    private func positionDefault() {
        guard let panel, let screen = NSScreen.main else { return }
        let side = tileSize
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.maxX - side - 28, y: visible.minY + 28))
    }

    private func applyChrome() {
        guard let panel else { return }
        panel.configure(shape: shape, size: tileSize, mirror: mirror)
        panel.onFrameChanged = { [geometry] frame in
            geometry.update(frame: frame, shape: self.shape, mirror: self.mirror, size: self.tileSize)
        }
        geometry.update(frame: panel.frame, shape: shape, mirror: mirror, size: tileSize)
    }
}

/// Lock-protected tile geometry shared with the recording thread.
final class TileGeometryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: CGRect = .zero
    private var shape: CameraShape = .circle
    private var mirror = true
    private var size: CGFloat = 220

    func update(frame: CGRect, shape: CameraShape, mirror: Bool, size: CGFloat) {
        lock.lock()
        self.frame = frame
        self.shape = shape
        self.mirror = mirror
        self.size = size
        lock.unlock()
    }

    var currentFrame: CGRect {
        lock.lock(); defer { lock.unlock() }
        return frame
    }

    func layout(displayOrigin: CGPoint, displayPointSize: CGSize) -> FrameCompositor.TileLayout {
        lock.lock()
        let f = frame
        let s = shape
        let m = mirror
        let side = f.width > 1 ? f.width : size
        lock.unlock()
        return FrameCompositor.TileLayout(
            shape: s,
            sizeInPoints: side,
            originInPoints: CGPoint(x: f.minX - displayOrigin.x, y: f.minY - displayOrigin.y),
            mirror: m,
            displayPointSize: displayPointSize
        )
    }
}

// MARK: - Panel

final class CameraTilePanel: NSPanel {
    private let rootView = PassthroughView()
    private let previewHost = PreviewHostView()
    private let borderLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()

    private var shape: CameraShape = .circle
    private var tileSize: CGFloat = 220
    private var mirror = true
    var onFrameChanged: ((CGRect) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .darkAqua)
        // Critical: no opaque backing store fill.
        ignoresMouseEvents = false

        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.layer?.isOpaque = false
        contentView = rootView

        previewHost.wantsLayer = true
        previewHost.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.addSubview(previewHost)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        borderLayer.lineWidth = 2.5
        borderLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        rootView.layer?.addSublayer(borderLayer)

        handleLayer.fillColor = NSColor.white.withAlphaComponent(0.4).cgColor
        handleLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        rootView.layer?.addSublayer(handleLayer)
    }

    func bind(session: AVCaptureSession) {
        previewHost.previewLayer.session = session
    }

    func configure(shape: CameraShape, size: CGFloat, mirror: Bool) {
        self.shape = shape
        self.tileSize = size
        self.mirror = mirror

        let frame = NSRect(origin: self.frame.origin, size: NSSize(width: size, height: size))
        setFrame(frame, display: true)

        // Ensure the window itself never paints.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        contentView?.wantsLayer = true
        contentView?.layer?.backgroundColor = NSColor.clear.cgColor
        contentView?.layer?.isOpaque = false

        layoutTile()
        invalidateShadow()
    }

    private func layoutTile() {
        let bounds = NSRect(origin: .zero, size: NSSize(width: tileSize, height: tileSize))
        rootView.frame = bounds
        previewHost.frame = bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Hard clip: only the shape is visible. Nothing square can show.
        let maskPath = shapePath(in: bounds.insetBy(dx: 0.5, dy: 0.5))
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = maskPath
        rootView.layer?.mask = mask
        rootView.layer?.masksToBounds = true

        previewHost.previewLayer.frame = bounds
        previewHost.previewLayer.videoGravity = .resizeAspectFill
        previewHost.previewLayer.masksToBounds = true
        // Mirror via affine transform on the preview layer.
        if mirror {
            previewHost.previewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        } else {
            previewHost.previewLayer.setAffineTransform(.identity)
        }

        borderLayer.frame = bounds
        borderLayer.path = shapePath(in: bounds.insetBy(dx: 1.25, dy: 1.25))
        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.6).cgColor
        borderLayer.lineWidth = 2.5

        // Drag handle near top of circle.
        let handleWidth: CGFloat = 34
        let handleHeight: CGFloat = 3
        let handleY: CGFloat = shape == .circle ? bounds.height * 0.78 : bounds.height - 16
        let handleRect = CGRect(
            x: (bounds.width - handleWidth) / 2,
            y: handleY,
            width: handleWidth,
            height: handleHeight
        )
        handleLayer.path = CGPath(roundedRect: handleRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)

        CATransaction.commit()
    }

    private func shapePath(in rect: CGRect) -> CGPath {
        switch shape {
        case .circle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .rounded:
            return CGPath(roundedRect: rect, cornerWidth: 28, cornerHeight: 28, transform: nil)
        case .square:
            return CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        performDrag(with: event)
        onFrameChanged?(frame)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        onFrameChanged?(frameRect)
    }
}

/// Root view that never draws a backdrop.
final class PassthroughView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only accept hits inside the masked circle (approximate with bounds; mask clips drawing).
        guard bounds.contains(point) else { return nil }
        return self
    }

    override func draw(_ dirtyRect: NSRect) {
        // Intentionally empty — no fill.
        NSColor.clear.setFill()
        dirtyRect.fill()
    }
}

final class PreviewHostView: NSView {
    override var isOpaque: Bool { false }
    let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        previewLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(previewLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        previewLayer.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        // no-op
    }
}
