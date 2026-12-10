import AppKit
import QuickLookThumbnailing
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var app: AppState
    @State private var appeared = false
    @State private var trimRequest: TrimRequest?
    @State private var armedHotKeyAction: GlobalHotKeyCenter.Action?
    @State private var hotKeyMonitor: Any?

    var body: some View {
        ZStack {
            background

            VStack(spacing: 0) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 18) {
                        header
                        modePicker
                        if !app.permissions.screenGranted
                            || (app.capturesMicrophone && !app.permissions.microphoneGranted)
                            || (app.mode == .streaming && !app.permissions.cameraGranted)
                        {
                            permissionsCard
                        }
                        sourceCard
                        if app.mode == .streaming {
                            cameraCard
                        }
                        audioCard
                        polishCard
                        optionsCard
                        preflightCard
                        recordingsCard
                    }
                    .padding(22)
                    .padding(.bottom, 4)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 8)
                }

                recordingDock
                    .opacity(appeared ? 1 : 0)
            }
        }
        .frame(width: 460)
        .sheet(item: $trimRequest) { request in
            TrimSheet(
                url: request.url,
                polishAvailable: app.polishSettings.changesVideo,
                onTrim: { range, applyingPolish in
                    Task { await app.trim(request.url, to: range, applyingPolish: applyingPolish) }
                }
            )
            .preferredColorScheme(.dark)
        }
        .onChange(of: configurationLocked) { _, locked in
            if locked { disarmHotKeyCapture() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            disarmHotKeyCapture()
        }
        .onDisappear {
            disarmHotKeyCapture()
        }
        .task {
            await app.bootstrap()
            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                appeared = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await app.refreshPreflight() }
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
            if app.recordingState == .recording || app.recordingState == .paused {
                LiveBadge(telemetry: app.telemetry, isPaused: app.recordingState == .paused)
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
        .disabled(configurationLocked)
        .opacity(configurationLocked ? 0.6 : 1)
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("Permissions")
            ForEach(PermissionKind.allCases) { kind in
                if (kind == .camera && app.mode == .screenOnly)
                    || (kind == .microphone && !app.capturesMicrophone) {
                    EmptyView()
                } else {
                    PermissionRow(
                        kind: kind,
                        granted: granted(kind),
                        onAllow: {
                            Task {
                                await app.permissions.request(kind)
                                await app.refreshDevices()
                            }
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

            Picker("Record", selection: $app.captureTargetKind) {
                ForEach(CaptureTargetKind.allCases) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: app.captureTargetKind) { _, kind in
                switch kind {
                case .window:
                    Task { await app.refreshWindows() }
                case .region:
                    // Switching to Region with nothing drawn yet has no useful state to
                    // show, so go straight to the picker instead of an empty card.
                    if app.captureRegion == nil {
                        Task { await app.selectCaptureRegion() }
                    }
                case .display:
                    break
                }
            }
            Text(app.captureTargetKind.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))

            switch app.captureTargetKind {
            case .display:
                labeledPicker("Display", selection: Binding(
                    get: { app.selectedDisplayID ?? app.displays.first?.id ?? 0 },
                    set: { app.chooseDisplay($0) }
                )) {
                    ForEach(app.displays) { display in
                        Text("\(display.name) · \(display.width)×\(display.height)")
                            .tag(display.id)
                    }
                }
            case .region:
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Region")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        Button(app.captureRegion == nil ? "Select region…" : "Reselect…") {
                            Task { await app.selectCaptureRegion() }
                        }
                        .buttonStyle(GhostButtonStyle())
                    }
                    if let summary = app.regionSummary {
                        Text(summary)
                            .font(.system(size: 11))
                            .foregroundStyle(app.regionDisplay == nil ? .orange : .white.opacity(0.45))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No region selected yet. Tap Select region, then drag a rectangle anywhere on screen.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .window:
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Window")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        Button("Refresh") {
                            Task { await app.refreshWindows() }
                        }
                        .buttonStyle(GhostButtonStyle())
                    }
                    Picker("Window", selection: Binding(
                        get: { app.selectedWindowID ?? app.windows.first?.id ?? 0 },
                        set: { app.selectedWindowID = $0 }
                    )) {
                        ForEach(app.windows) { window in
                            Text(window.displayName).tag(window.id)
                        }
                    }
                    .menuFieldStyle()
                    if app.windows.isEmpty {
                        Text("No shareable windows found. Open the app you want to record, then tap Refresh.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Only this window is recorded — other windows on top of it are not.")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if app.capturesMicrophone {
                labeledPicker("Microphone", selection: Binding(
                    get: { app.selectedMicID ?? app.mics.first?.id ?? "" },
                    set: { app.chooseMicrophone($0) }
                )) {
                    ForEach(app.mics) { mic in
                        Text(mic.name).tag(mic.id)
                    }
                }
            }

            if app.mode == .streaming {
                labeledPicker("Camera", selection: Binding(
                    get: { app.cameraManager.selectedDeviceID ?? app.cameras.first?.id ?? "" },
                    set: { app.chooseCamera($0) }
                )) {
                    ForEach(app.cameras) { cam in
                        Text(cam.name).tag(cam.id)
                    }
                }
            }
        }
        .cardStyle()
        .disabled(configurationLocked)
        .opacity(configurationLocked ? 0.6 : 1)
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

            VStack(alignment: .leading, spacing: 6) {
                Text("Position")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                Picker("Position", selection: $app.cameraLayout) {
                    ForEach(CameraLayout.allCases) { layout in
                        Label(layout.rawValue, systemImage: layout.symbolName).tag(layout)
                    }
                }
                .menuFieldStyle()
            }

            Toggle("Mirror camera", isOn: $app.mirrorCamera)
                .toggleStyle(.switch)
                .foregroundStyle(.white.opacity(0.85))

            Text(app.cameraLayout.isPinned
                ? "The tile is pinned to that corner of what you're recording and stays there when you resize it. Choose Floating to drag it yourself."
                : "Drag the floating tile to place your PiP. The recording composites a clean shaped tile (no window chrome). Control UI is excluded.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    private var audioCard: some View {
        RecordingAudioCard(
            telemetry: app.telemetry,
            systemGain: $app.systemGain,
            micGain: $app.micGain,
            capturesSystemAudio: $app.capturesSystemAudio,
            capturesMicrophone: $app.capturesMicrophone,
            reducesMicNoise: $app.reducesMicNoise,
            cancelsEcho: $app.cancelsEcho,
            configurationLocked: configurationLocked,
            isPaused: app.recordingState == .paused
        )
    }

    private var polishCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel("Cinematic polish")
                Spacer()
                Toggle("", isOn: $app.polishEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            Text(app.polishEnabled
                ? "After you stop, StreamCap renders a second file with these effects. Your original recording is never changed."
                : "Off — recordings are finished the moment you stop. You can still polish any of them later from its ⋯ menu; switch this on to adjust the effects.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)

            if app.polishEnabled {
                Toggle("Auto-zoom on clicks", isOn: $app.polishAutoZoom)
                    .foregroundStyle(.white.opacity(0.85))
                if app.polishAutoZoom {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Zoom strength")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.7))
                            Spacer()
                            Text(String(format: "%.1f×", app.polishZoomStrength))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Slider(value: $app.polishZoomStrength, in: 1.2...2.5, step: 0.1)
                            .tint(.cyan)
                    }
                }
                Toggle("Click highlights", isOn: $app.polishClickHighlights)
                    .foregroundStyle(.white.opacity(0.85))
                Toggle("Motion blur", isOn: $app.polishMotionBlur)
                    .foregroundStyle(.white.opacity(0.85))

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Padding")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        Text(app.polishPadding < 0.001 ? "Off" : String(format: "%.0f%%", app.polishPadding * 100))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Slider(value: $app.polishPadding, in: 0...0.15, step: 0.01)
                        .tint(.cyan)
                }

                if app.polishPadding > 0.001 {
                    HStack {
                        Text("Background")
                            .foregroundStyle(.white.opacity(0.8))
                        Spacer()
                        Picker("Background", selection: $app.polishBackground) {
                            ForEach(PolishBackground.allCases.filter { $0 != .none }) { background in
                                Text(background.rawValue).tag(background)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 130)
                    }
                    Toggle("Drop shadow", isOn: $app.polishShadow)
                        .foregroundStyle(.white.opacity(0.85))
                } else {
                    Text("Add padding to reveal a background, rounded corners, and a shadow.")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Text("Speed")
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Picker("Speed", selection: $app.polishSpeed) {
                        Text("1× (normal)").tag(1.0)
                        Text("1.25×").tag(1.25)
                        Text("1.5×").tag(1.5)
                        Text("2×").tag(2.0)
                    }
                    .labelsHidden()
                    .frame(width: 130)
                }
                if abs(app.polishSpeed - 1) > 0.001 {
                    Text("Speeding up drops the audio track — pitch-corrected stretching is not implemented, and chipmunked narration is worse than none.")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Label(
                    "Uses the pointer positions and clicks StreamCap notes with every recording. Needs no extra permission — StreamCap never reads your keystrokes.",
                    systemImage: "lock.shield"
                )
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
            }

        }
        .cardStyle()
        .disabled(configurationLocked)
        .opacity(configurationLocked ? 0.6 : 1)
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
                .menuFieldStyle()
                Text(qualityFootnote)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                // Warn on the *output* size rather than the preset name: 2160p is just
                // as expensive as Native, and Native on a small display is not.
                if let size = app.targetPixelSize,
                   case let out = app.captureQuality.outputSize(nativeWidth: size.width, nativeHeight: size.height),
                   max(out.width, out.height) > 1_920
                {
                    Label("Recording above 1080p uses substantially more CPU and power.", systemImage: "bolt.trianglebadge.exclamationmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
            }

            HStack {
                Text("Video codec")
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Picker("Video codec", selection: $app.videoCodec) {
                    ForEach(VideoCodecOption.allCases) { codec in
                        Text(codec.rawValue).tag(codec)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
            }
            Text(app.videoCodec.detail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))

            HStack {
                Text("Frame rate")
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Picker("", selection: $app.fps) {
                    Text("24 fps · Recommended").tag(24)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .labelsHidden()
                .frame(width: 110)
            }
            HStack {
                Text("Start countdown")
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Picker("Start countdown", selection: $app.countdownDuration) {
                    ForEach(CountdownDuration.allCases) { duration in
                        Text(duration.title).tag(duration)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Global shortcuts")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                ForEach(GlobalHotKeyCenter.Action.allCases) { action in
                    HotKeyRow(
                        title: action.title,
                        binding: app.hotKeyBindings[action] ?? action.defaultBinding,
                        isActive: app.activeHotKeys[action] != nil,
                        isRecording: armedHotKeyAction == action,
                        onToggleRecord: {
                            if armedHotKeyAction == action {
                                disarmHotKeyCapture()
                            } else {
                                armHotKeyCapture(for: action)
                            }
                        },
                        onReset: {
                            disarmHotKeyCapture()
                            app.resetHotKey(for: action)
                        }
                    )
                }
                Text("These work from any app and need no extra permission. A greyed shortcut is already owned by something else.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Show cursor", isOn: $app.showsCursor)
                .foregroundStyle(.white.opacity(0.85))
            Toggle("Hide this window while recording", isOn: $app.hidesWindowWhileRecording)
                .foregroundStyle(.white.opacity(0.85))
            Toggle("Stop automatically when the disk is nearly full", isOn: $app.stopsWhenDiskIsLow)
                .foregroundStyle(.white.opacity(0.85))
            Text("Stopping early keeps the file playable; letting the disk fill does not.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)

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
        .disabled(configurationLocked)
        .opacity(configurationLocked ? 0.6 : 1)
    }

    private var recordingsCard: some View {
        // Its own view so library updates (which arrive asynchronously as durations
        // load) redraw the list without invalidating the whole control panel.
        RecordingsCard(
            library: app.recordings,
            directory: app.outputDirectory,
            onError: { app.errorMessage = $0 },
            onDeleted: { app.forgetOutput($0) },
            onTrim: { trimRequest = TrimRequest(url: $0) },
            onPolish: { url in Task { await app.polish(url) } },
            onExportGIF: { url in Task { await app.exportGIF(from: url) } },
            onAddMusic: { url in Task { await app.addBackgroundMusic(to: url) } }
        )
    }

    private var preflightCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel("Preflight")
                Spacer()
                LivePreflightSummary(
                    telemetry: app.telemetry,
                    canStartRecording: app.canStartRecording,
                    storageState: storagePreflightState,
                    isPaused: app.recordingState == .paused,
                    isRecording: app.recordingState == .recording,
                    capturesSystemAudio: app.capturesSystemAudio,
                    capturesMicrophone: app.capturesMicrophone
                )
            }

            PreflightRow(
                icon: targetIcon,
                title: targetTitle,
                detail: screenPreflightDetail,
                state: screenPreflightState
            )
            if app.capturesMicrophone {
                LiveMicrophonePreflightRow(
                    telemetry: app.telemetry,
                    microphoneGranted: app.permissions.microphoneGranted,
                    microphoneName: app.selectedMic?.name,
                    preflightError: app.preflightMicError,
                    isPaused: app.recordingState == .paused
                )
            }
            if app.mode == .streaming {
                PreflightRow(
                    icon: "video.fill",
                    title: "Camera",
                    detail: cameraPreflightDetail,
                    state: cameraPreflightState
                )
            }
            PreflightRow(
                icon: "internaldrive.fill",
                title: "Storage",
                detail: app.diskSpaceLabel,
                state: storagePreflightState
            )
        }
        .cardStyle()
    }

    private var recordingDock: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    app.toggleRecording()
                } label: {
                    HStack(spacing: 10) {
                        if app.recordingState == .starting || app.recordingState == .stopping {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: recordButtonIcon)
                                .font(.system(size: 18, weight: .bold))
                        }
                        RecordButtonTitle(
                            telemetry: app.telemetry,
                            recordingState: app.recordingState,
                            mode: app.mode
                        )
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .fill(recordButtonGradient)
                    )
                    .shadow(color: recordShadow, radius: 14, y: 5)
                }
                .buttonStyle(.plain)
                .disabled(recordButtonDisabled)
                .opacity(recordButtonDisabled ? 0.55 : 1)

                if app.recordingState == .recording || app.recordingState == .paused {
                    Button {
                        app.togglePause()
                    } label: {
                        Label(
                            app.recordingState == .paused ? "Resume" : "Pause",
                            systemImage: app.recordingState == .paused ? "play.fill" : "pause.fill"
                        )
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .frame(height: 46)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.11))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if app.recordingState == .paused {
                HStack {
                    Spacer()
                    Label("Paused", systemImage: "pause.circle.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.orange)
                }
            }

            if let progress = app.renderProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(app.renderTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                        Spacer()
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                        if app.canCancelRender {
                            Button("Cancel") { app.cancelPolishing() }
                                .buttonStyle(GhostButtonStyle())
                        }
                    }
                    ProgressView(value: progress)
                        .tint(.cyan)
                }
            }

            footerStatus
        }
        .padding(.horizontal, 22)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.82))
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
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
                Label(statusMessage, systemImage: footerStatusIcon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(footerStatusColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(idleFooterText)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.bottom, 8)
    }

    private var idleFooterText: String {
        let fallback = "Recordings save to ~/Movies/StreamCap"
        guard let start = app.hotKeyLabel(for: .toggleRecording) else { return fallback }
        guard let pause = app.hotKeyLabel(for: .togglePause) else {
            return "\(start) start/stop — works from any app"
        }
        return "\(start) start/stop · \(pause) pause — works from any app"
    }

    private var footerStatusIcon: String {
        switch app.recordingState {
        case .countingDown: return "timer"
        case .starting, .stopping: return "hourglass"
        case .recording: return "record.circle.fill"
        case .paused: return "pause.circle.fill"
        case .idle, .failed: return "checkmark.circle.fill"
        }
    }

    private func armHotKeyCapture(for action: GlobalHotKeyCenter.Action) {
        let wasArmed = armedHotKeyAction != nil
        if let monitor = hotKeyMonitor {
            NSEvent.removeMonitor(monitor)
            hotKeyMonitor = nil
        }
        armedHotKeyAction = action
        // Unregister Carbon hotkeys while listening so pressing the other action's
        // existing shortcut reaches this monitor instead of firing the action.
        if !wasArmed {
            app.suspendGlobalHotKeys()
        }
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            // Escape backs out without changing anything.
            if event.keyCode == 53 {
                disarmHotKeyCapture()
                return nil
            }
            if let candidate = HotKeyBinding.from(event: event) {
                disarmHotKeyCapture(resume: false)
                app.setHotKey(candidate, for: action)
            }
            // Swallow everything while armed, so a rejected combination (no ⌘ or ⌃)
            // does not also type into whatever is behind this panel.
            return nil
        }
    }

    private func disarmHotKeyCapture(resume: Bool = true) {
        let wasArmed = armedHotKeyAction != nil || hotKeyMonitor != nil
        if let monitor = hotKeyMonitor {
            NSEvent.removeMonitor(monitor)
            hotKeyMonitor = nil
        }
        armedHotKeyAction = nil
        if wasArmed, resume {
            app.resumeGlobalHotKeys()
        }
    }

    private var footerStatusColor: Color {
        switch app.recordingState {
        case .paused: return .orange
        case .countingDown: return .yellow
        case .recording: return .red.opacity(0.85)
        case .idle, .starting, .stopping, .failed: return .white.opacity(0.6)
        }
    }

    private var screenPreflightState: PreflightIndicator {
        guard app.permissions.screenGranted else { return .error }
        return app.hasCaptureTarget ? .ready : .error
    }

    private var targetIcon: String {
        switch app.captureTargetKind {
        case .display: return "display"
        case .window: return "macwindow"
        case .region: return "rectangle.dashed"
        }
    }

    private var targetTitle: String {
        switch app.captureTargetKind {
        case .display: return "Screen"
        case .window: return "Window"
        case .region: return "Region"
        }
    }

    private var screenPreflightDetail: String {
        guard app.permissions.screenGranted else { return "Screen recording permission required" }
        if let name = app.targetName { return "\(name) ready" }
        switch app.captureTargetKind {
        case .display: return "No display available"
        case .window: return "No window selected"
        case .region:
            return app.captureRegion == nil
                ? "No region selected"
                : "That region's display is no longer connected"
        }
    }

    private var cameraPreflightState: PreflightIndicator {
        guard app.permissions.cameraGranted, app.selectedCamera != nil else { return .error }
        return app.cameraManager.errorMessage == nil ? .ready : .error
    }

    private var cameraPreflightDetail: String {
        guard app.permissions.cameraGranted else { return "Camera permission required" }
        guard let camera = app.selectedCamera else { return "No camera available" }
        return app.cameraManager.errorMessage ?? "\(camera.name) ready"
    }

    private var storagePreflightState: PreflightIndicator {
        guard let bytes = app.availableDiskBytes else { return .checking }
        if bytes < app.minimumRequiredDiskBytes { return .error }
        if bytes < max(app.minimumRequiredDiskBytes * 3, 5_000_000_000) { return .warning }
        return .ready
    }

    private var configurationLocked: Bool {
        app.recordingState.isActive
    }

    private var recordButtonDisabled: Bool {
        switch app.recordingState {
        case .starting, .stopping:
            return true
        case .idle, .failed:
            return !app.canStartRecording
        case .countingDown, .recording, .paused:
            return false
        }
    }

    private var recordButtonIcon: String {
        switch app.recordingState {
        case .countingDown:
            return "xmark.circle.fill"
        case .recording, .paused:
            return "stop.fill"
        case .idle, .starting, .stopping, .failed:
            return "record.circle.fill"
        }
    }

    private var recordButtonGradient: LinearGradient {
        switch app.recordingState {
        case .recording, .paused:
            return LinearGradient(colors: [Color.red.opacity(0.95), Color.orange.opacity(0.85)], startPoint: .leading, endPoint: .trailing)
        case .countingDown:
            return LinearGradient(colors: [Color.orange.opacity(0.95), Color.yellow.opacity(0.75)], startPoint: .leading, endPoint: .trailing)
        case .idle, .starting, .stopping, .failed:
            return LinearGradient(colors: [Color.cyan.opacity(0.95), Color.blue.opacity(0.85)], startPoint: .leading, endPoint: .trailing)
        }
    }

    private var recordShadow: Color {
        switch app.recordingState {
        case .recording, .paused: return Color.red.opacity(0.35)
        case .countingDown: return Color.orange.opacity(0.3)
        case .idle, .starting, .stopping, .failed: return Color.cyan.opacity(0.3)
        }
    }

    private func granted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .screen: return app.permissions.screenGranted
        case .camera: return app.permissions.cameraGranted
        case .microphone: return app.permissions.microphoneGranted
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        SectionLabel(text: text)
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
                .menuFieldStyle()
        }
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
        guard let size = app.targetPixelSize else {
            return "\(quality.rawValue) · \(quality.detail)"
        }
        let out = quality.outputSize(nativeWidth: size.width, nativeHeight: size.height)
        return "\(quality.rawValue) · \(out.width)×\(out.height)"
    }

    private var qualityFootnote: String {
        guard let size = app.targetPixelSize else {
            return app.captureQuality.detail
        }
        let out = app.captureQuality.outputSize(nativeWidth: size.width, nativeHeight: size.height)
        let sourceLabel: String
        switch app.captureTargetKind {
        case .display: sourceLabel = "Source display"
        case .window: sourceLabel = "Source window"
        case .region: sourceLabel = "Source region"
        }
        return "\(sourceLabel) \(size.width)×\(size.height) → record \(out.width)×\(out.height). \(app.captureQuality.detail)."
    }
}

/// The small all-caps heading at the top of each card.
private struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .tracking(1.1)
            .foregroundStyle(.white.opacity(0.4))
    }
}

private struct RecordingsCard: View {
    @ObservedObject var library: RecordingLibrary
    let directory: URL
    let onError: (String) -> Void
    let onDeleted: (URL) -> Void
    let onTrim: (URL) -> Void
    let onPolish: (URL) -> Void
    let onExportGIF: (URL) -> Void
    let onAddMusic: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel(text: "Recent recordings")
                Spacer()
                Button("Refresh") {
                    library.refresh(in: directory)
                }
                .buttonStyle(GhostButtonStyle())
            }

            if library.entries.isEmpty {
                Text("Nothing recorded yet. Finished files land in ~/Movies/StreamCap.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(library.entries) { entry in
                    RecordingRow(
                        entry: entry,
                        onOpen: { library.open(entry) },
                        onReveal: { library.reveal(entry) },
                        onTrim: { onTrim(entry.url) },
                        onPolish: { onPolish(entry.url) },
                        onExportGIF: { onExportGIF(entry.url) },
                        onAddMusic: { onAddMusic(entry.url) },
                        onDelete: {
                            do {
                                try library.moveToTrash(entry)
                                onDeleted(entry.url)
                            } catch {
                                onError("Could not move \(entry.name) to the Trash: \(error.localizedDescription)")
                            }
                        }
                    )
                }
            }
        }
        .cardStyle()
    }
}

private struct RecordingRow: View {
    let entry: RecordingEntry
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onTrim: () -> Void
    let onPolish: () -> Void
    let onExportGIF: () -> Void
    let onAddMusic: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false

    /// Exports only make sense for a video. The folder also holds GIFs and the cursor
    /// sidecars, and offering "make a GIF of this GIF" would be nonsense.
    private var isVideo: Bool {
        ["mp4", "mov", "m4v"].contains(entry.url.pathExtension.lowercased())
    }

    var body: some View {
        HStack(spacing: 10) {
            RecordingThumbnail(entry: entry)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
            }
            Spacer(minLength: 8)
            if isHovering {
                Button("Open", action: onOpen)
                    .buttonStyle(GhostButtonStyle())
                Button("Reveal", action: onReveal)
                    .buttonStyle(GhostButtonStyle())
                if isVideo {
                    Menu {
                        Button("Trim…", action: onTrim)
                        Button("Polish with current settings", action: onPolish)
                        Divider()
                        Button("Export as GIF…", action: onExportGIF)
                        Button("Add background music…", action: onAddMusic)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 22)
                    .help("Trim, polish, and export")
                }
                Button {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(GhostButtonStyle())
                .help("Move to Trash")
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        // Drag the row into Slack, Mail, a browser upload field, or Finder.
        .onDrag { NSItemProvider(contentsOf: entry.url) ?? NSItemProvider() }
        .help("Drag into another app to share this file")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.name), \(entry.subtitle)")
    }
}

/// A small preview of the file, so recordings can be told apart without opening them.
private struct RecordingThumbnail: View {
    let entry: RecordingEntry

    @State private var image: NSImage?

    private static let size = CGSize(width: 44, height: 28)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.white.opacity(0.06))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "film")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        // Keyed on size as well as path: a re-render overwrites the same file name.
        .task(id: "\(entry.url.path)|\(entry.byteSize)") {
            let request = QLThumbnailGenerator.Request(
                fileAt: entry.url,
                size: Self.size,
                scale: NSScreen.main?.backingScaleFactor ?? 2,
                representationTypes: .thumbnail
            )
            // Quick Look generates off the main thread and keeps its own cache.
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        }
    }
}

// MARK: - Pieces

private struct LiveBadge: View {
    @ObservedObject var telemetry: RecordingTelemetry
    let isPaused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isPaused ? "pause.fill" : "circle.fill")
                .font(.system(size: isPaused ? 8 : 7, weight: .bold))
                .foregroundStyle(isPaused ? Color.orange : Color.red)
                .shadow(color: badgeColor.opacity(0.8), radius: 4)
            Text(timeString)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(badgeColor.opacity(0.2)))
        .overlay(Capsule().strokeBorder(badgeColor.opacity(0.45), lineWidth: 1))
        .accessibilityLabel(isPaused ? "Recording paused" : "Recording")
        .accessibilityValue(timeString)
    }

    private var badgeColor: Color {
        isPaused ? .orange : .red
    }

    private var timeString: String {
        telemetry.elapsed.recordingClockString
    }
}

private struct RecordButtonTitle: View {
    @ObservedObject var telemetry: RecordingTelemetry
    let recordingState: RecordingState
    let mode: CaptureMode

    var body: some View {
        Text(title)
            .font(.system(size: 15, weight: .bold, design: .rounded))
    }

    private var title: String {
        switch recordingState {
        case .idle, .failed:
            return mode == .streaming ? "Start Stream Recording" : "Start Screen Recording"
        case .countingDown(let remaining):
            return "Cancel · Starting in \(remaining)"
        case .starting:
            return "Starting…"
        case .recording, .paused:
            return "Stop · \(telemetry.elapsed.recordingClockString)"
        case .stopping:
            return "Saving…"
        }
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

private enum PreflightIndicator {
    case ready
    case checking
    case warning
    case error
    case muted
    case paused

    var color: Color {
        switch self {
        case .ready: return .green
        case .checking: return .cyan
        case .warning: return .orange
        case .error: return .red
        case .muted: return .secondary
        case .paused: return .orange
        }
    }

    var symbol: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .checking: return "ellipsis.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        case .muted: return "speaker.slash.circle.fill"
        case .paused: return "pause.circle.fill"
        }
    }
}

private struct PreflightRow: View {
    let icon: String
    let title: String
    let detail: String
    let state: PreflightIndicator

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Image(systemName: state.symbol)
                .foregroundStyle(state.color)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One rebindable shortcut: click to arm, then press a combination.
private struct HotKeyRow: View {
    let title: String
    let binding: HotKeyBinding
    let isActive: Bool
    let isRecording: Bool
    let onToggleRecord: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
            Spacer()
            if !isActive, !isRecording {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .help("Another app already owns this combination.")
            }
            Button(isRecording ? "Press keys…" : binding.displayName) {
                onToggleRecord()
            }
            .buttonStyle(GhostButtonStyle())
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .opacity(isActive || isRecording ? 1 : 0.5)
            Button {
                onReset()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 10))
            }
            .buttonStyle(GhostButtonStyle())
            .help("Reset to the default shortcut")
        }
    }
}

private struct RecordingAudioCard: View {
    @ObservedObject var telemetry: RecordingTelemetry
    @Binding var systemGain: Double
    @Binding var micGain: Double
    @Binding var capturesSystemAudio: Bool
    @Binding var capturesMicrophone: Bool
    @Binding var reducesMicNoise: Bool
    @Binding var cancelsEcho: Bool
    let configurationLocked: Bool
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel(text: "Audio mix")

            GainSlider(
                title: "System audio",
                icon: "speaker.wave.2.fill",
                value: $systemGain,
                level: telemetry.systemAudioLevel,
                health: telemetry.systemAudioHealth,
                tint: .cyan,
                enabled: $capturesSystemAudio,
                canToggleEnabled: !configurationLocked,
                isPaused: isPaused
            )

            GainSlider(
                title: "Microphone",
                icon: "mic.fill",
                value: $micGain,
                level: telemetry.microphoneLevel,
                health: telemetry.microphoneHealth,
                tint: .pink,
                enabled: $capturesMicrophone,
                canToggleEnabled: !configurationLocked,
                isPaused: isPaused
            )

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Reduce background noise", isOn: $reducesMicNoise)
                    .foregroundStyle(.white.opacity(0.85))
                    // Changing this mid-recording would make the suppressor relearn the
                    // room and audibly duck the first fifth of a second.
                    .disabled(configurationLocked || !capturesMicrophone)
                Text("Removes steady noise like fans, hiss, and room tone from your voice. Keyboard clicks share their sound with speech and are not removed.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(configurationLocked ? 0.6 : 1)

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Cancel speaker echo", isOn: $cancelsEcho)
                    .foregroundStyle(.white.opacity(0.85))
                    // The canceller has to learn the room's echo path, and it needs the
                    // system-audio tap opened at start; neither can be arranged midway.
                    .disabled(configurationLocked || !capturesMicrophone)
                Text("Keeps what your speakers are playing from being recorded a second time through the microphone. Turn it off if you always wear headphones.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(configurationLocked ? 0.6 : 1)

            if telemetry.mixedAudioIsClipping {
                Label("Combined audio is clipping. Lower one or both gains.", systemImage: "waveform.badge.exclamationmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.red)
            }

            Text("Meters show the recorded signal after gain. Set either source to 0 to mute it; changes apply live.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
        }
        .cardStyle()
    }
}

private struct LivePreflightSummary: View {
    @ObservedObject var telemetry: RecordingTelemetry
    let canStartRecording: Bool
    let storageState: PreflightIndicator
    let isPaused: Bool
    let isRecording: Bool
    let capturesSystemAudio: Bool
    let capturesMicrophone: Bool

    private enum Status {
        case ready, paused, checking, setupNeeded, lowStorage, micMuted, checkAudio, clipping

        var title: String {
            switch self {
            case .ready: return "Ready"
            case .paused: return "Paused"
            case .checking: return "Checking…"
            case .setupNeeded: return "Setup needed"
            case .lowStorage: return "Low storage"
            case .micMuted: return "Mic muted"
            case .checkAudio: return "Check audio"
            case .clipping: return "Audio clipping"
            }
        }

        var icon: String {
            switch self {
            case .ready: return "checkmark.circle.fill"
            case .paused: return "pause.circle.fill"
            case .checking: return "ellipsis.circle.fill"
            default: return "exclamationmark.triangle.fill"
            }
        }

        var color: Color {
            switch self {
            case .ready: return .green
            case .checking: return .cyan
            case .clipping: return .red
            default: return .orange
            }
        }
    }

    var body: some View {
        let status = status
        Label(status.title, systemImage: status.icon)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(status.color)
    }

    private var status: Status {
        if telemetry.mixedAudioIsClipping
            || telemetry.microphoneHealth == .clipping
            || telemetry.systemAudioHealth == .clipping
        {
            return .clipping
        }
        if isPaused { return .paused }
        if storageState == .checking || (capturesMicrophone && telemetry.microphoneHealth == .listening) {
            return .checking
        }
        if !canStartRecording { return .setupNeeded }
        if storageState == .warning { return .lowStorage }
        if !capturesMicrophone {
            return isRecording && capturesSystemAudio && telemetry.systemAudioHealth == .silent ? .checkAudio : .ready
        }
        if telemetry.microphoneHealth == .inactive { return .micMuted }
        if telemetry.microphoneHealth == .silent || telemetry.microphoneHealth == .unavailable {
            return .checkAudio
        }
        if isRecording, capturesSystemAudio, telemetry.systemAudioHealth == .silent {
            return .checkAudio
        }
        return .ready
    }
}

private struct LiveMicrophonePreflightRow: View {
    @ObservedObject var telemetry: RecordingTelemetry
    let microphoneGranted: Bool
    let microphoneName: String?
    let preflightError: String?
    let isPaused: Bool

    var body: some View {
        PreflightRow(
            icon: "mic.fill",
            title: "Microphone",
            detail: detail,
            state: state
        )
    }

    private var state: PreflightIndicator {
        guard microphoneGranted, microphoneName != nil else { return .error }
        if isPaused { return .paused }
        switch telemetry.microphoneHealth {
        case .healthy: return .ready
        case .listening: return .checking
        case .inactive: return .muted
        case .silent: return .warning
        case .clipping, .unavailable: return .error
        }
    }

    private var detail: String {
        guard microphoneGranted else { return "Microphone permission required" }
        guard let microphoneName else { return "Selected microphone is unavailable" }
        if isPaused { return "\(microphoneName) · monitoring paused" }
        if let preflightError { return preflightError }
        switch telemetry.microphoneHealth {
        case .inactive: return "\(microphoneName) is muted"
        case .listening: return "Listening to \(microphoneName)…"
        case .healthy: return "\(microphoneName) · signal detected"
        case .silent: return "\(microphoneName) · no signal detected"
        case .clipping: return "\(microphoneName) · input is clipping"
        case .unavailable: return "\(microphoneName) · no input received"
        }
    }
}

private struct GainSlider: View {
    let title: String
    let icon: String
    @Binding var value: Double
    let level: AudioLevelSample
    let health: AudioSignalHealth
    let tint: Color
    @Binding var enabled: Bool
    let canToggleEnabled: Bool
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(title, systemImage: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Text(healthLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(healthColor)
                Spacer()
                Text(percentLabel)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                Toggle("", isOn: $enabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .scaleEffect(0.8)
                    .disabled(!canToggleEnabled)
                    .accessibilityLabel("Capture \(title.lowercased())")
            }
            Slider(value: $value, in: 0...1.5, step: 0.01)
                .tint(tint)
                .disabled(!enabled)
                .opacity(!enabled ? 0.4 : 1)
                .accessibilityLabel("\(title) gain")
                .accessibilityValue(percentLabel)
            AudioMeter(level: level, isEnabled: meterEnabled)
        }
    }

    private var meterEnabled: Bool {
        !isPaused && enabled && value > 0.001 && health != .inactive
    }

    private var percentLabel: String {
        if !enabled { return "Off" }
        return "\(Int((value * 100).rounded()))%"
    }

    private var healthLabel: String {
        if isPaused { return "Paused" }
        if !enabled { return "Off" }
        switch health {
        case .inactive: return title == "System audio" ? "During recording" : "Muted"
        case .listening: return "Listening"
        case .healthy: return "Signal"
        case .silent: return "No signal"
        case .clipping: return "Clipping"
        case .unavailable: return "Unavailable"
        }
    }

    private var healthColor: Color {
        if !enabled { return .secondary }
        if isPaused { return .orange }
        switch health {
        case .healthy: return .green
        case .listening: return .cyan
        case .silent: return .orange
        case .clipping, .unavailable: return .red
        case .inactive: return .secondary
        }
    }
}

private struct AudioMeter: View {
    let level: AudioLevelSample
    let isEnabled: Bool

    var body: some View {
        GeometryReader { geometry in
            let rmsX = geometry.size.width * meterPosition(level.rms)
            let peakX = geometry.size.width * meterPosition(level.peak)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.07))
                LinearGradient(
                    stops: [
                        .init(color: .green, location: 0),
                        .init(color: .green, location: 0.72),
                        .init(color: .yellow, location: 0.86),
                        .init(color: .red, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .mask(alignment: .leading) {
                    Capsule().frame(width: isEnabled ? rmsX : 0)
                }
                if isEnabled, peakX > 1 {
                    Capsule()
                        .fill(level.peak >= 0.98 ? Color.red : Color.white.opacity(0.9))
                        .frame(width: 2)
                        .offset(x: min(peakX, geometry.size.width - 2))
                }
            }
        }
        .frame(height: 7)
        .animation(.linear(duration: 0.1), value: level)
        .accessibilityElement()
        .accessibilityLabel("Live audio level")
        .accessibilityValue(accessibilityLevel)
    }

    private func meterPosition(_ amplitude: Float) -> CGFloat {
        guard amplitude > 0.000_1 else { return 0 }
        let decibels = 20 * log10(Double(amplitude))
        return CGFloat(min(max((decibels + 60) / 60, 0), 1))
    }

    private var accessibilityLevel: String {
        guard isEnabled else { return "Inactive" }
        let decibels = 20 * log10(Double(max(level.peak, 0.000_1)))
        return "\(Int(decibels.rounded())) decibels"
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
    /// The filled field every menu picker in the panel sits in.
    func menuFieldStyle() -> some View {
        self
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

