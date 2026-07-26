import AppKit

/// A non-interactive HUD shown on the selected display before capture starts.
/// It is dismissed before ScreenCaptureKit begins, so it never appears in output.
@MainActor
final class CountdownOverlayController {
    private let panel: NSPanel
    private let countLabel = NSTextField(labelWithString: "3")

    init() {
        let size = NSSize(width: 190, height: 190)
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let material = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 36
        material.layer?.cornerCurve = .continuous
        material.layer?.borderWidth = 1
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        let title = NSTextField(labelWithString: "Recording starts in")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.alignment = .center
        title.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = .monospacedDigitSystemFont(ofSize: 76, weight: .bold)
        countLabel.textColor = .white
        countLabel.alignment = .center
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.setAccessibilityLabel("Recording countdown")

        material.addSubview(title)
        material.addSubview(countLabel)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: material.topAnchor, constant: 30),
            title.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            countLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            countLabel.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            countLabel.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            countLabel.bottomAnchor.constraint(equalTo: material.bottomAnchor, constant: -24),
        ])
        panel.contentView = material
    }

    func show(remaining: Int, displayID: CGDirectDisplayID?) {
        countLabel.stringValue = "\(remaining)"
        countLabel.setAccessibilityValue("\(remaining) seconds")

        let selectedScreen = displayID.flatMap { id in
            NSScreen.screens.first { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }
        }
        let targetFrame = selectedScreen?.frame ?? NSScreen.main?.frame ?? .zero
        let origin = NSPoint(
            x: targetFrame.midX - panel.frame.width / 2,
            y: targetFrame.midY - panel.frame.height / 2
        )
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}
