import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var app: AppState
    @State private var appeared = false

    var body: some View {
        ZStack {
            background

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 18) {
                    header
                    modePicker
                    if !app.permissions.screenGranted
                        || !app.permissions.microphoneGranted
                        || (app.mode == .streaming && !app.permissions.cameraGranted)
                    {
                        permissionsCard
                    }
                    sourceCard
                    if app.mode == .streaming {
                        cameraCard
                    }
                    audioCard
                    optionsCard
                    recordSection
                    footerStatus
                }
                .padding(22)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 8)
            }
        }
        .frame(width: 460)
        .task {
            await app.bootstrap()
            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                appeared = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await app.permissions.refresh() }
        }
    }

    private var background: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.07, green: 0.08, blue: 0.12),
                    Color(red: 0.10, green: 0.11, blue: 0.16),
                    Color(red: 0.06, green: 0.09, blue: 0.11),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(Color.cyan.opacity(0.10))
                .frame(width: 280, height: 280)
                .blur(radius: 50)
                .offset(x: 160, y: -220)

            Circle()
                .fill(Color.purple.opacity(0.10))
                .frame(width: 260, height: 260)
                .blur(radius: 55)
                .offset(x: -170, y: 260)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.cyan.opacity(0.9), Color.blue.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 42, height: 42)
                    .shadow(color: .cyan.opacity(0.35), radius: 12, y: 4)
                Image(systemName: "record.circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("StreamCap")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Screen + streaming-style camera tile")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            if app.recordingState == .recording {
                LiveBadge(elapsed: app.elapsed)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 2)
        // Hidden title bar: drag the header to move the window.
        .background(WindowDragRegion())
    }

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("Mode")
            HStack(spacing: 10) {
                ForEach(CaptureMode.allCases) { mode in
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            app.mode = mode
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: mode == .screenOnly ? "rectangle.dashed" : "person.crop.circle.badge.video")
                                Text(mode.rawValue)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text(mode.subtitle)
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(.white)
                        .padding(12)
                        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(app.mode == mode ? Color.white.opacity(0.12) : Color.white.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    app.mode == mode ? Color.cyan.opacity(0.55) : Color.white.opacity(0.06),
                                    lineWidth: 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .cardStyle()
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("Permissions")
            ForEach(PermissionKind.allCases) { kind in
                if kind == .camera && app.mode == .screenOnly {
                    EmptyView()
                } else {
                    PermissionRow(
                        kind: kind,
                        granted: granted(kind),
                        onAllow: {
                            Task { await app.permissions.request(kind) }
                        },
                        onSettings: {
                            app.permissions.openSystemSettings(for: kind)
                        }
                    )
                }
            }
        }
        .cardStyle()
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("Capture source")
            labeledPicker("Display", selection: Binding(
                get: { app.selectedDisplayID ?? app.displays.first?.id ?? 0 },
                set: { app.selectedDisplayID = $0 }
            )) {
                ForEach(app.displays) { display in
                    Text("\(display.name) · \(display.width)×\(display.height)")
                        .tag(display.id)
                }
            }

            labeledPicker("Microphone", selection: Binding(
                get: { app.selectedMicID ?? app.mics.first?.id ?? "" },
                set: { app.selectedMicID = $0 }
            )) {
                ForEach(app.mics) { mic in
                    Text(mic.name).tag(mic.id)
                }
            }

            if app.mode == .streaming {
                labeledPicker("Camera", selection: Binding(
                    get: { app.cameraManager.selectedDeviceID ?? app.cameras.first?.id ?? "" },
                    set: {
                        app.cameraManager.selectedDeviceID = $0
                        app.cameraManager.restartIfNeeded()
                        if app.mode == .streaming {
                            app.overlay.show()
                        }
                    }
                )) {
                    ForEach(app.cameras) { cam in
                        Text(cam.name).tag(cam.id)
                    }
                }
            }
        }
        .cardStyle()
    }

    private var cameraCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel("Camera tile")
                Spacer()
                Toggle(app.overlay.isVisible ? "Visible" : "Hidden", isOn: Binding(
                    get: { app.overlay.isVisible },
                    set: { show in
                        if show { app.overlay.show() } else { app.overlay.hide() }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                Text(app.overlay.isVisible ? "On screen" : "Hidden")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Picker("Shape", selection: $app.cameraShape) {
                ForEach(CameraShape.allCases) { shape in
                    Text(shape.rawValue).tag(shape)
                }
            }
            .pickerStyle(.segmented)

            if app.cameraShape == .rectangle {
                Text("Rectangle keeps the camera’s native aspect ratio (\(aspectLabel)).")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(app.cameraShape == .rectangle ? "Width" : "Size")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Text(tileSizeLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                }
                Slider(value: $app.tileSize, in: 140...480, step: 10)
                    .tint(.cyan)
            }

            Toggle("Mirror camera", isOn: $app.mirrorCamera)
                .toggleStyle(.switch)
                .foregroundStyle(.white.opacity(0.85))

            Text("Drag the floating tile to place your PiP. The recording composites a clean shaped tile (no window chrome). Control UI is excluded.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private var audioCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionLabel("Audio mix")

            GainSlider(
                title: "System audio",
                icon: "speaker.wave.2.fill",
                value: $app.systemGain,
                tint: .cyan,
                enabled: $app.capturesSystemAudio
            )

            GainSlider(
                title: "Microphone",
                icon: "mic.fill",
                value: $app.micGain,
                tint: .pink,
                enabled: .constant(true)
            )

            Text("Levels are independent. Set either to 0 to mute that source. Changes apply live while recording.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
        }
        .cardStyle()
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("Options")

            VStack(alignment: .leading, spacing: 6) {
                Text("Capture quality")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                Picker("Capture quality", selection: $app.captureQuality) {
                    ForEach(CaptureQuality.allCases) { quality in
                        Text(qualityLabel(quality)).tag(quality)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                Text(qualityFootnote)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
            }

            HStack {
                Text("Frame rate")
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Picker("", selection: $app.fps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .labelsHidden()
                .frame(width: 110)
            }
            Toggle("Show cursor", isOn: $app.showsCursor)
                .foregroundStyle(.white.opacity(0.85))
            HStack {
                Button("Open Movies/StreamCap") {
                    app.openOutputFolder()
                }
                .buttonStyle(GhostButtonStyle())
                Spacer()
                if app.lastOutputURL != nil {
                    Button("Reveal last") {
                        app.revealLastOutput()
                    }
                    .buttonStyle(GhostButtonStyle())
                }
            }
        }
        .cardStyle()
    }

    private var recordSection: some View {
        VStack(spacing: 12) {
            Button {
                app.toggleRecording()
            } label: {
                HStack(spacing: 10) {
                    if app.recordingState == .starting || app.recordingState == .stopping {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: app.recordingState == .recording ? "stop.fill" : "record.circle.fill")
                            .font(.system(size: 18, weight: .bold))
                    }
                    Text(recordButtonTitle)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(recordButtonGradient)
                )
                .shadow(color: recordShadow, radius: 16, y: 6)
            }
            .buttonStyle(.plain)
            .disabled(app.recordingState == .starting || app.recordingState == .stopping)
            .keyboardShortcut(.space, modifiers: [])
        }
    }

    private var footerStatus: some View {
        VStack(spacing: 6) {
            if let errorMessage = app.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let statusMessage = app.statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Recordings save to ~/Movies/StreamCap")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.bottom, 8)
    }

    private var recordButtonTitle: String {
        switch app.recordingState {
        case .idle, .failed:
            return app.mode == .streaming ? "Start Stream Recording" : "Start Screen Recording"
        case .starting:
            return "Starting…"
        case .recording:
            return "Stop · \(formatElapsed(app.elapsed))"
        case .stopping:
            return "Saving…"
        }
    }

    private var recordButtonGradient: LinearGradient {
        if app.recordingState == .recording {
            return LinearGradient(colors: [Color.red.opacity(0.95), Color.orange.opacity(0.85)], startPoint: .leading, endPoint: .trailing)
        }
        return LinearGradient(colors: [Color.cyan.opacity(0.95), Color.blue.opacity(0.85)], startPoint: .leading, endPoint: .trailing)
    }

    private var recordShadow: Color {
        app.recordingState == .recording ? Color.red.opacity(0.35) : Color.cyan.opacity(0.3)
    }

    private func granted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .screen: return app.permissions.screenGranted
        case .camera: return app.permissions.cameraGranted
        case .microphone: return app.permissions.microphoneGranted
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .tracking(1.1)
            .foregroundStyle(.white.opacity(0.4))
    }

    private func labeledPicker<SelectionValue: Hashable, Content: View>(
        _ title: String,
        selection: Binding<SelectionValue>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
            Picker(title, selection: selection, content: content)
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
        }
    }

    private func formatElapsed(_ t: TimeInterval) -> String {
        let total = Int(t)
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }

    private var aspectLabel: String {
        let r = app.cameraManager.aspectRatio
        if abs(r - 16.0 / 9.0) < 0.05 { return "16:9" }
        if abs(r - 4.0 / 3.0) < 0.05 { return "4:3" }
        if abs(r - 1.0) < 0.05 { return "1:1" }
        return String(format: "%.2f:1", r)
    }

    private var tileSizeLabel: String {
        let size = CameraShape.tileSize(
            for: app.cameraShape,
            longEdge: CGFloat(app.tileSize),
            aspectRatio: app.cameraManager.aspectRatio
        )
        return "\(Int(size.width))×\(Int(size.height))"
    }

    private func qualityLabel(_ quality: CaptureQuality) -> String {
        guard let display = app.selectedDisplay else {
            return "\(quality.rawValue) · \(quality.detail)"
        }
        let out = quality.outputSize(nativeWidth: display.width, nativeHeight: display.height)
        return "\(quality.rawValue) · \(out.width)×\(out.height)"
    }

    private var qualityFootnote: String {
        guard let display = app.selectedDisplay else {
            return app.captureQuality.detail
        }
        let out = app.captureQuality.outputSize(nativeWidth: display.width, nativeHeight: display.height)
        return "Source display \(display.width)×\(display.height) → record \(out.width)×\(out.height). \(app.captureQuality.detail)."
    }
}

// MARK: - Pieces

private struct LiveBadge: View {
    let elapsed: TimeInterval

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .shadow(color: .red.opacity(0.8), radius: 4)
            Text(timeString)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.red.opacity(0.2)))
        .overlay(Capsule().strokeBorder(Color.red.opacity(0.45), lineWidth: 1))
    }

    private var timeString: String {
        let total = Int(elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct PermissionRow: View {
    let kind: PermissionKind
    let granted: Bool
    let onAllow: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.seal.fill" : "lock.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Text(kind.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            if granted {
                Text("Allowed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.green.opacity(0.9))
            } else {
                Button("Allow", action: onAllow)
                    .buttonStyle(GhostButtonStyle())
                Button("Settings", action: onSettings)
                    .buttonStyle(GhostButtonStyle())
            }
        }
    }
}

private struct GainSlider: View {
    let title: String
    let icon: String
    @Binding var value: Double
    let tint: Color
    @Binding var enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
                Text(percentLabel)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                if title == "System audio" {
                    Toggle("", isOn: $enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .scaleEffect(0.8)
                }
            }
            Slider(value: $value, in: 0...1.5, step: 0.01)
                .tint(tint)
                .disabled(title == "System audio" && !enabled)
                .opacity(title == "System audio" && !enabled ? 0.4 : 1)
            // Simple level rail
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.06))
                    Capsule()
                        .fill(tint.opacity(0.75))
                        .frame(width: max(4, geo.size.width * CGFloat(min(value / 1.5, 1))))
                }
            }
            .frame(height: 4)
        }
    }

    private var percentLabel: String {
        if title == "System audio" && !enabled { return "Off" }
        return "\(Int((value * 100).rounded()))%"
    }
}

private struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.55 : 0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.06 : 0.08))
            )
    }
}

private extension View {
    func cardStyle() -> some View {
        self
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.045))
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(.ultraThinMaterial.opacity(0.35))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
            )
    }
}

/// Makes a SwiftUI region drag the hosting NSWindow (for hidden title bars).
private struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = DragNSView()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class DragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

