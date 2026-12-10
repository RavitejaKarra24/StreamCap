import AppKit

/// Drag-to-select overlay used to pick a capture region.
///
/// One panel per screen, so a region can be drawn on any display and the dimming
/// covers all of them. The panels are torn down before `selectRegion` returns, long
/// before capture starts, and they belong to StreamCap so they are in the recorder's
/// exclusion set either way.
@MainActor
final class RegionSelectionController {
    private var panels: [RegionSelectionPanel] = []
    private var continuation: CheckedContinuation<CaptureRegion?, Never>?

    var isSelecting: Bool { !panels.isEmpty }

    /// Shows the overlay and resolves with the drawn region, or `nil` if it was
    /// canceled. `initial` is drawn as the starting selection so reselecting shows
    /// what is currently set rather than an empty screen.
    func selectRegion(initial: CaptureRegion?) async -> CaptureRegion? {
        // A second call while one is open would strand the first continuation forever.
        if isSelecting {
            finish(with: nil)
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            present(initial: initial)
        }
    }

    private func present(initial: CaptureRegion?) {
        NSApp.activate(ignoringOtherApps: true)

        for screen in NSScreen.screens {
            let panel = RegionSelectionPanel(screen: screen)
            let view = panel.selectionView

            // Seed the existing selection onto the screen it was drawn on, converted
            // back into that panel's coordinates.
            if let initial, initial.displayID == screen.displayID {
                view.selection = panel.convertFromScreen(initial.appKitFrame)
            }

            view.onDragBegan = { [weak self, weak panel] in
                self?.clearSelections(except: panel)
            }
            view.onCommit = { [weak self, weak panel] rect in
                guard let self, let panel else { return }
                let region = CaptureRegion(
                    displayID: screen.displayID ?? CGMainDisplayID(),
                    appKitFrame: panel.convertToScreen(rect).integral
                )
                self.finish(with: region.isUsable ? region : nil)
            }
            view.onCancel = { [weak self] in
                self?.finish(with: nil)
            }

            panels.append(panel)
            panel.orderFrontRegardless()
        }

        // No screens means no panels, and nothing would ever resume the continuation.
        guard let keyPanel = panels.first(where: { $0.selectionView.selection != nil })
            ?? panels.first
        else {
            finish(with: nil)
            return
        }
        // Key focus has to land on the selection view for Escape and Return to work
        // immediately, before the user clicks anywhere.
        keyPanel.makeKeyAndOrderFront(nil)
        keyPanel.makeFirstResponder(keyPanel.selectionView)
    }

    /// A drag on one screen clears whatever was drawn on the others, so the overlay
    /// never shows two selections at once when only one can be recorded.
    private func clearSelections(except keeper: RegionSelectionPanel?) {
        for panel in panels where panel !== keeper {
            panel.selectionView.selection = nil
        }
    }

    private func finish(with region: CaptureRegion?) {
        for panel in panels {
            panel.selectionView.onCommit = nil
            panel.selectionView.onCancel = nil
            panel.selectionView.onDragBegan = nil
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()

        // Clear the stored continuation before resuming: `finish` runs from panel
        // callbacks, and resuming twice traps.
        let pending = continuation
        continuation = nil
        pending?.resume(returning: region)
    }
}

// MARK: - Panel

final class RegionSelectionPanel: NSPanel {
    let selectionView = RegionSelectionView()

    // Borderless panels refuse key status by default, which would swallow Escape.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    init(screen: NSScreen) {
        // Deliberately not `.nonactivatingPanel`: unlike the camera tile, this overlay
        // needs key status so Escape and Return reach it.
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // Above the menu bar and the floating camera tile, so the whole screen dims.
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false

        selectionView.frame = NSRect(origin: .zero, size: screen.frame.size)
        selectionView.autoresizingMask = [.width, .height]
        contentView = selectionView
        initialFirstResponder = selectionView

        setFrame(screen.frame, display: true)
    }
}

// MARK: - View

final class RegionSelectionView: NSView {
    /// Fires when a fresh drag starts, so sibling screens can clear their selection.
    var onDragBegan: (() -> Void)?
    /// The committed rectangle, in this view's coordinates.
    var onCommit: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    var selection: CGRect? {
        didSet {
            guard selection != oldValue else { return }
            needsDisplay = true
        }
    }

    private var anchor: CGPoint?

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    /// The overlay appears over whatever app was in front, so the first click has to
    /// start a drag rather than merely focusing the window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        anchor = point
        selection = CGRect(origin: point, size: .zero)
        onDragBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        selection = CGRect(
            x: min(anchor.x, point.x),
            y: min(anchor.y, point.y),
            width: abs(point.x - anchor.x),
            height: abs(point.y - anchor.y)
        ).intersection(bounds)
    }

    override func mouseUp(with event: NSEvent) {
        defer { anchor = nil }
        guard let selection, selection.width >= CaptureRegion.minimumEdge,
              selection.height >= CaptureRegion.minimumEdge
        else {
            // A plain click or a sliver is almost always a misfire. Clear it and leave
            // the overlay up rather than canceling out of the picker entirely.
            self.selection = nil
            return
        }
        onCommit?(selection.integral)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Escape
            onCancel?()
        case 36, 76: // Return, keypad Enter
            if let selection, selection.width >= CaptureRegion.minimumEdge,
               selection.height >= CaptureRegion.minimumEdge
            {
                onCommit?(selection.integral)
            }
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Dim everything, then punch the selection out with an even-odd fill so the
        // area being recorded is shown at full brightness.
        let shade = NSBezierPath(rect: bounds)
        if let selection {
            shade.appendRect(selection)
        }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.45).setFill()
        shade.fill()

        guard let selection, selection.width > 1, selection.height > 1 else {
            drawHint()
            return
        }

        NSColor.white.withAlphaComponent(0.95).setStroke()
        let border = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1.5
        border.stroke()

        drawSizeLabel(for: selection)
    }

    private func drawHint() {
        let text = "Drag to select an area  ·  Esc to cancel"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.85),
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding = NSSize(width: 18, height: 11)
        let box = NSRect(
            x: bounds.midX - (size.width + padding.width * 2) / 2,
            y: bounds.midY - (size.height + padding.height * 2) / 2,
            width: size.width + padding.width * 2,
            height: size.height + padding.height * 2
        )
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
        (text as NSString).draw(
            at: NSPoint(x: box.minX + padding.width, y: box.minY + padding.height),
            withAttributes: attributes
        )
    }

    /// Point dimensions, matching what the rest of the panel reports for a window.
    private func drawSizeLabel(for selection: CGRect) {
        let text = "\(Int(selection.width.rounded())) × \(Int(selection.height.rounded()))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding = NSSize(width: 8, height: 5)
        let boxSize = NSSize(
            width: size.width + padding.width * 2,
            height: size.height + padding.height * 2
        )
        // Above the selection normally; inside it when there is no room at the top.
        var origin = NSPoint(x: selection.minX, y: selection.maxY + 6)
        if origin.y + boxSize.height > bounds.maxY {
            origin.y = selection.maxY - boxSize.height - 6
        }
        origin.x = min(max(origin.x, bounds.minX + 4), bounds.maxX - boxSize.width - 4)

        let box = NSRect(origin: origin, size: boxSize)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(
            at: NSPoint(x: box.minX + padding.width, y: box.minY + padding.height),
            withAttributes: attributes
        )
    }
}
