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
    /// Camera width/height ratio used for Rectangle shape.
    @Published var aspectRatio: CGFloat = 16.0 / 9.0
    @Published var layout: CameraLayout = .floating
    /// The recorded area in AppKit points, used to place a pinned tile. `nil` when no
    /// target is resolved yet, in which case a pinned layout falls back to floating.
    private var contentFrame: CGRect?

    private var panel: CameraTilePanel?
    private weak var cameraManager: CameraManager?
    /// Latest geometry readable from the video queue without hopping to MainActor.
    private let geometry = TileGeometryBox()
    /// Where the tile was left last time, so a familiar layout survives relaunches.
    private var restoredOrigin: CGPoint?

    func attach(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
    }

    /// Seeds the saved position. Called before the panel exists, so it is applied
    /// when the tile is first shown.
    func restoreOrigin(_ origin: CGPoint?) {
        restoredOrigin = origin
    }

    /// Current tile origin in AppKit screen points, for persisting across launches.
    var currentOrigin: CGPoint? {
        panel?.frame.origin
    }

    func show() {
        guard let cameraManager else { return }
        if panel == nil {
            panel = CameraTilePanel()
            positionDefault()
        }
        if cameraManager.aspectRatio > 0.1 {
            aspectRatio = cameraManager.aspectRatio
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
        if let cameraManager, cameraManager.aspectRatio > 0.1 {
            aspectRatio = cameraManager.aspectRatio
        }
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

    /// Thread-safe snapshot for the recorder's video callback. `contentFrame` is the
    /// captured display or window in AppKit screen points.
    nonisolated func layoutSnapshot(contentFrame: CGRect) -> FrameCompositor.TileLayout {
        geometry.layout(contentFrame: contentFrame)
    }

    private func tilePixelSize() -> CGSize {
        CameraShape.tileSize(for: shape, longEdge: tileSize, aspectRatio: aspectRatio)
    }

    private func positionDefault() {
        guard let panel else { return }
        let size = tilePixelSize()
        if let restoredOrigin, Self.isOnAnyScreen(origin: restoredOrigin, size: size) {
            panel.setFrameOrigin(restoredOrigin)
            return
        }
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 28, y: visible.minY + 28))
    }

    /// A saved position becomes unreachable when a display is unplugged; fall back
    /// to the default corner rather than stranding the tile off-screen.
    private static func isOnAnyScreen(origin: CGPoint, size: CGSize) -> Bool {
        let frame = CGRect(origin: origin, size: size)
        return NSScreen.screens.contains { $0.frame.intersects(frame) }
    }

    /// Sets the layout and the area a pinned tile is measured against. Safe to call
    /// repeatedly — it is driven from the same sink as shape and size changes.
    func applyLayout(_ layout: CameraLayout, contentFrame: CGRect?) {
        self.layout = layout
        self.contentFrame = contentFrame
        repositionIfPinned()
    }

    /// Re-pins the tile after anything that changes its size or its target. A pinned
    /// tile that kept a stale origin would drift out of the corner as the slider moves.
    private func repositionIfPinned() {
        guard let panel, layout.isPinned, let contentFrame,
              let origin = layout.origin(for: tilePixelSize(), in: contentFrame)
        else { return }
        panel.setFrameOrigin(origin)
    }

    private func applyChrome() {
        guard let panel else { return }
        let size = tilePixelSize()
        panel.isDraggable = !layout.isPinned
        panel.configure(shape: shape, size: size, mirror: mirror)
        repositionIfPinned()
        // Capture values, never `self`: the panel holds this closure, so capturing the
        // controller would form a retain cycle and read main-actor state off the main queue.
        let shape = shape
        let mirror = mirror
        panel.onFrameChanged = { [geometry] frame in
            geometry.update(frame: frame, shape: shape, mirror: mirror, size: size)
        }
        geometry.update(frame: panel.frame, shape: shape, mirror: mirror, size: size)
    }
}

extension CameraShape {
    /// `longEdge` is the size slider value (width for landscape rectangle, side for squares/circle).
    static func tileSize(for shape: CameraShape, longEdge: CGFloat, aspectRatio: CGFloat) -> CGSize {
        let edge = max(longEdge, 80)
        guard shape == .rectangle else {
            return CGSize(width: edge, height: edge)
        }
        let ratio = max(aspectRatio, 0.2)
        // Treat slider as width for typical landscape cameras.
        if ratio >= 1 {
            return CGSize(width: edge, height: edge / ratio)
        } else {
            // Portrait camera: slider controls height.
            return CGSize(width: edge * ratio, height: edge)
        }
    }
}

/// Lock-protected tile geometry shared with the recording thread.
final class TileGeometryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: CGRect = .zero
    private var shape: CameraShape = .circle
    private var mirror = true
    private var size: CGSize = CGSize(width: 220, height: 220)

    func update(frame: CGRect, shape: CameraShape, mirror: Bool, size: CGSize) {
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

    func layout(contentFrame: CGRect) -> FrameCompositor.TileLayout {
        lock.lock()
        let f = frame
        let s = shape
        let m = mirror
        let sz: CGSize = {
            if f.width > 1, f.height > 1 { return f.size }
            return size
        }()
        lock.unlock()
        return FrameCompositor.TileLayout(
            shape: s,
            sizeInPoints: sz,
            originInPoints: CGPoint(
                x: f.minX - contentFrame.minX,
                y: f.minY - contentFrame.minY
            ),
            mirror: m,
            contentPointSize: contentFrame.size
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
    private var tileSize: CGSize = CGSize(width: 220, height: 220)
    private var mirror = true
    /// False while a pinned layout owns the position, so a stray drag cannot knock the
    /// tile out of the corner the user chose.
    var isDraggable = true {
        didSet { isMovableByWindowBackground = isDraggable }
    }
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

        // `performDrag(with:)` blocks until the mouse is released and moves the window
        // without routing through `setFrame(_:display:)`. Without this observer the
        // recorded tile would snap to its new position only after the drag ended.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidMove),
            name: NSWindow.didMoveNotification,
            object: self
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func windowDidMove() {
        onFrameChanged?(frame)
    }

    func bind(session: AVCaptureSession) {
        previewHost.previewLayer.session = session
    }

    func configure(shape: CameraShape, size: CGSize, mirror: Bool) {
        self.shape = shape
        self.tileSize = size
        self.mirror = mirror

        let frame = NSRect(origin: self.frame.origin, size: size)
        setFrame(frame, display: true)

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
        let bounds = NSRect(origin: .zero, size: tileSize)
        rootView.frame = bounds
        previewHost.frame = bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let maskPath = shapePath(in: bounds.insetBy(dx: 0.5, dy: 0.5))
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = maskPath
        rootView.layer?.mask = mask
        rootView.layer?.masksToBounds = true

        previewHost.previewLayer.frame = bounds
        // Rectangle keeps full frame (aspect-fit). Others fill the shape.
        previewHost.previewLayer.videoGravity = shape == .rectangle ? .resizeAspect : .resizeAspectFill
        previewHost.previewLayer.masksToBounds = true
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

        let handleWidth: CGFloat = 34
        let handleHeight: CGFloat = 3
        let handleY: CGFloat = shape == .circle ? bounds.height * 0.78 : bounds.height - 14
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
        case .rectangle:
            let r = min(16, min(rect.width, rect.height) * 0.08)
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isDraggable else { return }
        performDrag(with: event)
        onFrameChanged?(frame)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        onFrameChanged?(frameRect)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(point)
        onFrameChanged?(frame)
    }
}

/// Root view that never draws a backdrop.
final class PassthroughView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        return self
    }

    override func draw(_ dirtyRect: NSRect) {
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
