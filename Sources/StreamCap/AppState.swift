import AppKit
import AVFoundation
import Combine
import Foundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var mode: CaptureMode = .streaming
    @Published var recordingState: RecordingState = .idle
    @Published var lastOutputURL: URL?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    let telemetry = RecordingTelemetry()
    let recordings = RecordingLibrary()
    @Published private(set) var preflightMicError: String?
    @Published private(set) var availableDiskBytes: Int64?
    @Published private(set) var hotKeysActive = false

    @Published var captureTargetKind: CaptureTargetKind = .display
    @Published var displays: [DisplayChoice] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var windows: [WindowChoice] = []
    @Published var selectedWindowID: CGWindowID?
    @Published var cameras: [CameraChoice] = []
    @Published var mics: [MicChoice] = []
    @Published var selectedMicID: String?

    @Published var systemGain: Double = 1.0
    @Published var micGain: Double = 1.0
    @Published var capturesSystemAudio = true
    @Published var showsCursor = true
    @Published var fps: Int = 24
    @Published var captureQuality: CaptureQuality = .high
    @Published var videoCodec: VideoCodecOption = .h264
    @Published var countdownDuration: CountdownDuration = .threeSeconds
    @Published var hidesWindowWhileRecording = false
    @Published var stopsWhenDiskIsLow = true

    @Published var cameraShape: CameraShape = .circle
    @Published var tileSize: Double = 220
    @Published var mirrorCamera = true

    let permissions = PermissionMonitor()
    let cameraManager = CameraManager()
    let overlay = CameraOverlayController()
    private let countdownOverlay = CountdownOverlayController()
    private let recorder = ScreenRecorder()
    private let preferences = Preferences()
    private lazy var preflightMicMonitor = PreflightMicMonitor(
        onLevel: { sample in
            Task { @MainActor [weak self] in
                self?.receiveAudioLevel(.preflightMicrophone, sample: sample)
            }
        },
        onError: { error in
            Task { @MainActor [weak self] in
                self?.preflightMicError = error.localizedDescription
                self?.telemetry.microphoneHealth = .unavailable
            }
        }
    )

    private var timer: Timer?
    private var meterTimer: Timer?
    private var countdownTask: Task<Void, Never>?
    private var activeSegmentStartedAt: TimeInterval?
    private var elapsedBeforeActiveSegment: TimeInterval = 0
    private var microphoneMonitorStartedAt: Date?
    private var systemMonitorStartedAt: Date?
    private var lastMicrophoneSampleAt: Date?
    private var lastSystemSampleAt: Date?
    private var lastMicrophoneSignalAt: Date?
    private var lastSystemSignalAt: Date?
    private var lastMeterPublicationAt: Date?
    private var microphoneSignalDetectedSinceStart = false
    private var microphoneClippingUntil: Date?
    private var systemClippingUntil: Date?
    private var mixedAudioClippingUntil: Date?
    private var lastDiskRefreshAt: Date?
    /// What the preflight monitor is currently listening to. Restarting it reopens an
    /// `AVCaptureSession` and may switch the system default input, so it must only
    /// happen when the selection actually changed.
    private var isPreflightMicRunning = false
    private var preflightMicDeviceID: String?
    /// The devices the user actually chose, as opposed to whatever is plugged in now.
    private var desiredDisplayID: CGDirectDisplayID?
    private var desiredMicID: String?
    private var desiredCameraID: String?
    private var hiddenMainWindow: NSWindow?
    private var isLoadingPreferences = true
    private var cancellables = Set<AnyCancellable>()

    var selectedDisplay: DisplayChoice? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first
    }

    var selectedWindow: WindowChoice? {
        windows.first(where: { $0.id == selectedWindowID })
    }

    var selectedMic: MicChoice? {
        guard let selectedMicID else { return nil }
        return mics.first(where: { $0.id == selectedMicID })
    }

    var selectedCamera: CameraChoice? {
        guard let selectedDeviceID = cameraManager.selectedDeviceID else { return nil }
        return cameras.first(where: { $0.id == selectedDeviceID })
    }

    /// Pixel dimensions of whatever is currently targeted.
    var targetPixelSize: (width: Int, height: Int)? {
        switch captureTargetKind {
        case .display:
            return selectedDisplay.map { ($0.width, $0.height) }
        case .window:
            return selectedWindow.map { ($0.width, $0.height) }
        }
    }

    var targetName: String? {
        switch captureTargetKind {
        case .display: return selectedDisplay?.name
        case .window: return selectedWindow?.displayName
        }
    }

    var hasCaptureTarget: Bool {
        targetPixelSize != nil
    }

    var minimumRequiredDiskBytes: Int64 {
        guard let size = targetPixelSize else { return 1_000_000_000 }
        let output = captureQuality.outputSize(nativeWidth: size.width, nativeHeight: size.height)
        let videoBitsPerSecond = Int64(Double(output.width * output.height) * videoCodec.bitsPerPixel)
        let audioBitsPerSecond: Int64 = 192_000
        let fiveMinutes = ((videoBitsPerSecond + audioBitsPerSecond) / 8) * 300
        return max(fiveMinutes, 1_000_000_000)
    }

    /// Floor at which an in-flight recording is stopped rather than allowed to fail.
    private var lowDiskAbortBytes: Int64 {
        max(minimumRequiredDiskBytes / 10, 300_000_000)
    }

    var hasEnoughDiskSpace: Bool {
        availableDiskBytes.map { $0 >= minimumRequiredDiskBytes } ?? false
    }

    var diskSpaceLabel: String {
        guard let availableDiskBytes else { return "Checking available space…" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        return "\(formatter.string(fromByteCount: availableDiskBytes)) available"
    }

    var canStartRecording: Bool {
        permissions.screenGranted
            && permissions.microphoneGranted
            && hasCaptureTarget
            && selectedMic != nil
            && (mode == .screenOnly || (
                permissions.cameraGranted
                    && selectedCamera != nil
                    && cameraManager.errorMessage == nil
            ))
            && hasEnoughDiskSpace
    }

    var canRecord: Bool {
        canStartRecording && !recordingState.isActive
    }

    var outputDirectory: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        return movies.appendingPathComponent("StreamCap", isDirectory: true)
    }

    init() {
        loadPreferences()

        overlay.attach(cameraManager: cameraManager)
        // Bubble nested observable changes into the control panel UI.
        overlay.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        cameraManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        permissions.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // `[weak self]` belongs on the *outer* closure. Putting it only on the inner
        // `Task` still captures `self` strongly to form the weak reference, closing a
        // cycle through the recorder's stored callbacks.
        recorder.onError = { [weak self] error in
            Task { @MainActor in
                self?.handleRecorderError(error)
            }
        }
        recorder.onAudioLevel = { [weak self] source, sample in
            Task { @MainActor in
                self?.receiveAudioLevel(source, sample: sample)
            }
        }
        recorder.onMixedAudioClipping = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.mixedAudioClippingUntil = Date().addingTimeInterval(2)
                self.telemetry.mixedAudioIsClipping = true
            }
        }
        recorder.onWriterFailure = { [weak self] message in
            Task { @MainActor in
                guard let self, self.recordingState.isCapturing else { return }
                self.errorMessage = "Recording stopped: \(message)"
                await self.stopRecording(statusOverride: "Recording stopped — the file could not be written.")
            }
        }

        // Live gain updates while recording.
        Publishers.CombineLatest($systemGain, $micGain)
            .debounce(for: .milliseconds(40), scheduler: RunLoop.main)
            .sink { [weak self] system, mic in
                self?.recorder.updateGains(system: Float(system), mic: Float(mic))
            }
            .store(in: &cancellables)

        Publishers.CombineLatest3($cameraShape, $tileSize, $mirrorCamera)
            .combineLatest(cameraManager.$aspectRatio)
            .sink { [weak self] shapeSizeMirror, aspect in
                guard let self else { return }
                let (shape, size, mirror) = shapeSizeMirror
                self.overlay.shape = shape
                self.overlay.tileSize = CGFloat(size)
                self.overlay.mirror = mirror
                if aspect > 0.1 {
                    self.overlay.aspectRatio = aspect
                }
                self.overlay.sync()
            }
            .store(in: &cancellables)

        $mode
            .sink { [weak self] mode in
                self?.handleModeChange(mode)
            }
            .store(in: &cancellables)

        $selectedMicID
            .removeDuplicates()
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.restartPreflightMicMonitoring()
            }
            .store(in: &cancellables)

        // Xcode 15 and newer SDKs import these AVFoundation constants under
        // different Swift names, so use their stable notification names.
        let deviceChanges = Publishers.Merge(
            NotificationCenter.default.publisher(
                for: Notification.Name("AVCaptureDeviceWasConnectedNotification")
            ),
            NotificationCenter.default.publisher(
                for: Notification.Name("AVCaptureDeviceWasDisconnectedNotification")
            )
        )
        deviceChanges
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { await self?.refreshDevices() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { await self?.refreshDevices() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.countdownTask?.cancel()
                self?.countdownOverlay.hide()
                self?.savePreferences()
            }
            .store(in: &cancellables)

        // The tile position is not a published property, so it has no `persist` sink.
        // Capturing it whenever focus leaves means a force-quit or crash still keeps
        // the layout someone just spent time arranging.
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.savePreferences()
            }
            .store(in: &cancellables)

        observePreferenceChanges()
        installGlobalHotKeys()
        startMeterTimer()
    }

    // MARK: - Preferences

    private func loadPreferences() {
        mode = preferences.decode(.mode, default: mode)
        captureTargetKind = preferences.decode(.captureTargetKind, default: captureTargetKind)
        captureQuality = preferences.decode(.captureQuality, default: captureQuality)
        videoCodec = preferences.decode(.videoCodec, default: videoCodec)
        countdownDuration = preferences.decode(.countdownDuration, default: countdownDuration)
        cameraShape = preferences.decode(.cameraShape, default: cameraShape)
        fps = preferences.int(.fps, default: fps)
        showsCursor = preferences.bool(.showsCursor, default: showsCursor)
        capturesSystemAudio = preferences.bool(.capturesSystemAudio, default: capturesSystemAudio)
        mirrorCamera = preferences.bool(.mirrorCamera, default: mirrorCamera)
        hidesWindowWhileRecording = preferences.bool(.hidesWindowWhileRecording, default: hidesWindowWhileRecording)
        stopsWhenDiskIsLow = preferences.bool(.stopsWhenDiskIsLow, default: stopsWhenDiskIsLow)
        systemGain = min(max(preferences.double(.systemGain, default: systemGain), 0), 1.5)
        micGain = min(max(preferences.double(.micGain, default: micGain), 0), 1.5)
        tileSize = min(max(preferences.double(.tileSize, default: tileSize), 140), 480)
        desiredMicID = preferences.string(.selectedMicID)
        desiredCameraID = preferences.string(.selectedCameraID)
        desiredDisplayID = preferences.string(.selectedDisplayID).flatMap(UInt32.init)
        selectedMicID = desiredMicID
        cameraManager.selectedDeviceID = desiredCameraID
        selectedDisplayID = desiredDisplayID
        if let x = preferences.optionalDouble(.tileOriginX),
           let y = preferences.optionalDouble(.tileOriginY)
        {
            overlay.restoreOrigin(CGPoint(x: x, y: y))
        }
        // `fps` and quality come from a menu, but a hand-edited domain could hold anything.
        if ![24, 30, 60].contains(fps) { fps = 24 }
        isLoadingPreferences = false
    }

    private func observePreferenceChanges() {
        persist($mode) { $0.set($1, for: .mode) }
        persist($captureTargetKind) { $0.set($1, for: .captureTargetKind) }
        persist($captureQuality) { $0.set($1, for: .captureQuality) }
        persist($videoCodec) { $0.set($1, for: .videoCodec) }
        persist($countdownDuration) { $0.set($1, for: .countdownDuration) }
        persist($cameraShape) { $0.set($1, for: .cameraShape) }
        persist($fps) { $0.set($1, for: .fps) }
        persist($showsCursor) { $0.set($1, for: .showsCursor) }
        persist($capturesSystemAudio) { $0.set($1, for: .capturesSystemAudio) }
        persist($mirrorCamera) { $0.set($1, for: .mirrorCamera) }
        persist($hidesWindowWhileRecording) { $0.set($1, for: .hidesWindowWhileRecording) }
        persist($stopsWhenDiskIsLow) { $0.set($1, for: .stopsWhenDiskIsLow) }
        persist($tileSize) { $0.set($1, for: .tileSize) }
        // Device IDs are deliberately absent here: they are written by `chooseDisplay`,
        // `chooseMicrophone`, and `chooseCamera` so that an automatic fallback to
        // whatever happens to be connected never overwrites a real choice.

        // Gains move continuously while dragging; write at most a few times a second.
        persist($systemGain.debounce(for: .milliseconds(400), scheduler: RunLoop.main)) {
            $0.set($1, for: .systemGain)
        }
        persist($micGain.debounce(for: .milliseconds(400), scheduler: RunLoop.main)) {
            $0.set($1, for: .micGain)
        }
    }

    /// Mirrors a published property into `UserDefaults`. Writes are suppressed while
    /// `loadPreferences` is running so restoring a value never rewrites it.
    private func persist<P: Publisher>(
        _ publisher: P,
        _ write: @escaping (Preferences, P.Output) -> Void
    ) where P.Failure == Never {
        publisher
            .sink { [weak self] value in
                guard let self, !self.isLoadingPreferences else { return }
                write(self.preferences, value)
            }
            .store(in: &cancellables)
    }

    /// Persists values that are not driven by a published property.
    func savePreferences() {
        guard !isLoadingPreferences else { return }
        if let origin = overlay.currentOrigin {
            preferences.set(Double(origin.x), for: .tileOriginX)
            preferences.set(Double(origin.y), for: .tileOriginY)
        }
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        await permissions.refresh()
        // Request camera up-front in stream mode so the tile can appear immediately.
        if mode == .streaming, !permissions.cameraGranted {
            await permissions.request(.camera)
        }
        await refreshDevices()
        refreshDiskCapacity()
        recordings.refresh(in: outputDirectory)
        handleModeChange(mode)
    }

    func refreshPreflight() async {
        await permissions.refresh()
        await refreshDevices()
        refreshDiskCapacity()
        recordings.refresh(in: outputDirectory)
    }

    /// Picking a device the user did not ask for — because theirs is unplugged right
    /// now — must not overwrite what they chose. `desired*` holds the saved choice and
    /// only changes when someone actually picks something; the `selected*` properties
    /// are the live session and fall back freely.
    private func resolveSelection<ID: Equatable>(
        desired: ID?,
        current: ID?,
        available: [ID]
    ) -> ID? {
        if let desired, available.contains(desired) { return desired }
        if let current, available.contains(current) { return current }
        return available.first
    }

    func refreshDevices() async {
        do {
            displays = try await DisplayEnumerator.loadDisplays()
            selectedDisplayID = resolveSelection(
                desired: desiredDisplayID,
                current: selectedDisplayID,
                available: displays.map(\.id)
            )
        } catch {
            errorMessage = "Could not list displays: \(error.localizedDescription)"
        }

        // Window enumeration is only meaningful once screen recording is allowed, and
        // it is comparatively expensive, so skip it when a display is the target.
        if permissions.screenGranted, captureTargetKind == .window {
            await refreshWindows()
        }

        cameraManager.refreshDevices(preferring: desiredCameraID)
        cameras = cameraManager.devices

        mics = MicCapture.availableInputs()
        selectedMicID = resolveSelection(
            desired: desiredMicID,
            current: selectedMicID,
            available: mics.map(\.id)
        )
        restartPreflightMicMonitoring()
    }

    // MARK: - Explicit device choices

    /// Called from the pickers. Unlike the automatic fallbacks in `refreshDevices`,
    /// these record the choice as the one to restore next launch.
    func chooseDisplay(_ id: CGDirectDisplayID?) {
        desiredDisplayID = id
        selectedDisplayID = id
        preferences.set(id.map(String.init), for: .selectedDisplayID)
    }

    func chooseMicrophone(_ id: String?) {
        desiredMicID = id
        selectedMicID = id
        preferences.set(id, for: .selectedMicID)
    }

    func chooseCamera(_ id: String?) {
        desiredCameraID = id
        cameraManager.selectedDeviceID = id
        cameraManager.restartIfNeeded()
        preferences.set(id, for: .selectedCameraID)
        if mode == .streaming {
            overlay.show()
        }
    }

    func refreshWindows() async {
        do {
            windows = try await WindowEnumerator.loadWindows()
            if selectedWindowID == nil || !windows.contains(where: { $0.id == selectedWindowID }) {
                selectedWindowID = windows.first?.id
            }
        } catch {
            errorMessage = "Could not list windows: \(error.localizedDescription)"
        }
    }

    func handleModeChange(_ mode: CaptureMode) {
        switch mode {
        case .screenOnly:
            overlay.hide()
            cameraManager.stop()
        case .streaming:
            cameraManager.refreshDevices()
            overlay.shape = cameraShape
            overlay.tileSize = CGFloat(tileSize)
            overlay.mirror = mirrorCamera
            if cameraManager.aspectRatio > 0.1 {
                overlay.aspectRatio = cameraManager.aspectRatio
            }
            if permissions.cameraGranted {
                cameraManager.start()
                overlay.show()
            } else {
                // Still place the tile shell; camera fills in once allowed.
                overlay.show()
                Task { [weak self] in
                    await self?.permissions.request(.camera)
                    guard let self, self.permissions.cameraGranted else { return }
                    self.cameraManager.start()
                    self.overlay.show()
                }
            }
        }
    }

    // MARK: - Global shortcuts

    private func installGlobalHotKeys() {
        let registered = GlobalHotKeyCenter.shared.register { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecording: self.toggleRecording()
            case .togglePause: self.togglePause()
            }
        }
        hotKeysActive = registered
    }

    // MARK: - Recording control

    func toggleRecording() {
        switch recordingState {
        case .idle, .failed:
            beginRecording()
        case .countingDown:
            cancelCountdown()
        case .recording, .paused:
            Task { await stopRecording() }
        case .starting, .stopping:
            break
        }
    }

    func togglePause() {
        switch recordingState {
        case .recording:
            guard let pauseBoundary = recorder.pause() else { return }
            freezeElapsedTime(at: pauseBoundary)
            recordingState = .paused
            telemetry.microphoneLevel = .silent
            telemetry.systemAudioLevel = .silent
            telemetry.microphoneHealth = .inactive
            telemetry.systemAudioHealth = .inactive
            statusMessage = "Recording paused."
        case .paused:
            guard let resumeBoundary = recorder.resume() else { return }
            activeSegmentStartedAt = resumeBoundary
            recordingState = .recording
            microphoneMonitorStartedAt = Date()
            systemMonitorStartedAt = capturesSystemAudio ? Date() : nil
            statusMessage = "Recording resumed."
        case .idle, .countingDown, .starting, .stopping, .failed:
            break
        }
    }

    private func beginRecording() {
        guard canStartRecording else {
            errorMessage = "Resolve the preflight checks before recording."
            return
        }
        errorMessage = nil
        statusMessage = nil
        countdownTask?.cancel()

        let seconds = countdownDuration.rawValue
        guard seconds > 0 else {
            recordingState = .starting
            Task { await startRecording() }
            return
        }

        countdownTask = Task { [weak self] in
            guard let self else { return }
            for remaining in stride(from: seconds, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                recordingState = .countingDown(remaining)
                statusMessage = "Recording starts in \(remaining)…"
                countdownOverlay.show(
                    remaining: remaining,
                    displayID: countdownDisplayID
                )
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            countdownOverlay.hide()
            countdownTask = nil
            recordingState = .starting
            await startRecording()
        }
    }

    /// Where the countdown HUD belongs — the recorded display, or the display holding
    /// the recorded window.
    private var countdownDisplayID: CGDirectDisplayID? {
        switch captureTargetKind {
        case .display:
            return selectedDisplay?.id
        case .window:
            guard let frame = selectedWindow?.appKitFrame else { return selectedDisplay?.id }
            let screen = NSScreen.screens.first { $0.frame.intersects(frame) }
            return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownOverlay.hide()
        recordingState = .idle
        statusMessage = "Countdown canceled."
        restartPreflightMicMonitoring()
    }

    func startRecording() async {
        recordingState = .starting
        errorMessage = nil
        statusMessage = nil
        await permissions.refresh()
        refreshDiskCapacity()

        guard permissions.screenGranted else {
            failRecordingStart("Screen & System Audio permission is required.")
            return
        }
        guard permissions.microphoneGranted else {
            failRecordingStart("Microphone permission is required.")
            return
        }
        guard selectedMic != nil else {
            failRecordingStart("Select an available microphone.")
            return
        }

        let target: CaptureTarget
        let contentFrame: CGRect
        switch captureTargetKind {
        case .display:
            guard let display = selectedDisplay else {
                failRecordingStart("Select a display to capture.")
                return
            }
            target = .display(display.scDisplay)
            contentFrame = display.appKitFrame
        case .window:
            // Re-resolve: the chosen window may have closed while the panel sat open.
            // Pin the intended ID first — `refreshWindows` falls back to the first
            // window when a selection disappears, and silently recording a different
            // app's window is far worse than refusing to start.
            let intendedWindowID = selectedWindowID
            await refreshWindows()
            guard let window = windows.first(where: { $0.id == intendedWindowID }) else {
                failRecordingStart("That window is no longer open. Pick another one.")
                return
            }
            target = .window(window.scWindow)
            contentFrame = window.appKitFrame
        }

        guard hasEnoughDiskSpace else {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useGB, .useMB]
            formatter.countStyle = .file
            let required = formatter.string(fromByteCount: minimumRequiredDiskBytes)
            failRecordingStart("At least \(required) of free disk space is required for this quality.")
            return
        }

        if mode == .streaming {
            if !permissions.cameraGranted {
                await permissions.request(.camera)
            }
            guard permissions.cameraGranted else {
                failRecordingStart("Camera permission is required for Stream + Cam mode.")
                return
            }
            guard selectedCamera != nil else {
                failRecordingStart("Select an available camera.")
                return
            }
            cameraManager.start()
            overlay.shape = cameraShape
            overlay.tileSize = CGFloat(tileSize)
            overlay.mirror = mirrorCamera
            if cameraManager.aspectRatio > 0.1 {
                overlay.aspectRatio = cameraManager.aspectRatio
            }
            overlay.show()
            // Give the camera a moment to produce a first frame before recording.
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        await preflightMicMonitor.stopAndWait()
        isPreflightMicRunning = false
        resetAudioHealthTracking()

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let filename = "StreamCap_\(formatter.string(from: Date())).mp4"
        let url = outputDirectory.appendingPathComponent(filename)

        // Exclude ALL StreamCap windows from the display capture — the camera tile is
        // software-composited into frames so recordings never pick up window chrome.
        //
        // `windowNumber` is a signed `Int`, and AppKit uses out-of-range sentinels for
        // windows the window server never gave a real slot: `NSStatusBarWindow` reports
        // 4294967296, exactly one past `UInt32.max`. `CGWindowID` is a `UInt32`, so a
        // plain conversion traps. Such windows have no window-server ID to exclude
        // anyway, so skipping them loses nothing.
        var exclude = Set<CGWindowID>()
        for window in NSApp.windows {
            guard let windowID = CGWindowID(exactly: window.windowNumber) else { continue }
            exclude.insert(windowID)
        }

        let useComposite = mode == .streaming
        let overlayRef = overlay

        let config = RecorderConfiguration(
            target: target,
            excludeWindowIDs: exclude,
            capturesSystemAudio: capturesSystemAudio,
            fps: fps,
            quality: captureQuality,
            codec: videoCodec,
            showsCursor: showsCursor,
            systemGain: Float(systemGain),
            micGain: Float(micGain),
            selectedMicID: selectedMicID,
            outputURL: url,
            compositeCamera: useComposite,
            cameraFrameProvider: useComposite ? { [cameraManager] in cameraManager.latestFrame() } : nil,
            tileLayoutProvider: useComposite ? {
                overlayRef.layoutSnapshot(contentFrame: contentFrame)
            } : nil
        )

        do {
            try await recorder.start(config: config)
            recordingState = .recording
            lastOutputURL = url
            startTimer()
            hideMainWindowIfRequested()
            let micLabel = recorder.activeMicName.isEmpty ? "mic" : recorder.activeMicName
            statusMessage = capturesSystemAudio
                ? "Recording… (system + \(micLabel))"
                : "Recording… (\(micLabel))"
        } catch {
            recordingState = .failed(error.localizedDescription)
            errorMessage = error.localizedDescription
            stopTimer()
            restartPreflightMicMonitoring()
        }
    }

    private func failRecordingStart(_ message: String) {
        countdownOverlay.hide()
        recordingState = .failed(message)
        errorMessage = message
        statusMessage = nil
        restartPreflightMicMonitoring()
    }

    private func handleRecorderError(_ error: Error) {
        let message = error.localizedDescription
        errorMessage = message
        // A microphone that would not open is a warning: system audio and video keep
        // recording, and the mix simply has no narration.
        if let recorderError = error as? ScreenRecorderError, recorderError.isRecoverable {
            return
        }
        guard recordingState.isActive else { return }
        Task { [weak self] in
            guard let self else { return }
            self.recordingState = .failed(message)
            self.stopTimer()
            _ = await self.recorder.stop()
            self.showMainWindowIfHidden()
            self.restartPreflightMicMonitoring()
            self.recordings.refresh(in: self.outputDirectory)
        }
    }

    func stopRecording(statusOverride: String? = nil) async {
        guard recordingState != .stopping else { return }
        recordingState = .stopping
        statusMessage = "Finalizing…"
        let url = await recorder.stop()
        stopTimer()
        recordingState = .idle
        telemetry.systemAudioLevel = .silent
        telemetry.systemAudioHealth = .inactive
        mixedAudioClippingUntil = nil
        telemetry.mixedAudioIsClipping = false
        showMainWindowIfHidden()
        restartPreflightMicMonitoring()
        refreshDiskCapacity()
        if let url {
            lastOutputURL = url
            statusMessage = statusOverride ?? "Saved \(url.lastPathComponent)"
        } else {
            statusMessage = statusOverride ?? "Recording stopped."
        }
        recordings.refresh(in: outputDirectory)
    }

    // MARK: - Window visibility

    /// The SwiftUI control panel. Matched on window traits rather than title so a
    /// localized or renamed window still resolves, while the floating camera tile,
    /// the countdown HUD, and the status-bar window are all skipped.
    private var mainWindow: NSWindow? {
        NSApp.windows.first { window in
            !(window is NSPanel)
                && window.styleMask.contains(.titled)
                && window.canBecomeMain
        }
    }

    private func hideMainWindowIfRequested() {
        guard hidesWindowWhileRecording, let window = mainWindow, window.isVisible else { return }
        hiddenMainWindow = window
        window.orderOut(nil)
    }

    func showMainWindowIfHidden() {
        guard let window = hiddenMainWindow else { return }
        hiddenMainWindow = nil
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Brings the control panel back from the menu bar or a shortcut.
    func activateControlPanel() {
        showMainWindowIfHidden()
        if let window = mainWindow {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Output helpers

    func revealLastOutput() {
        guard let lastOutputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastOutputURL])
    }

    /// Drops "Reveal last" when that file has just been trashed, so the menu item and
    /// button stop pointing at something that is no longer there.
    func forgetOutput(_ url: URL) {
        guard lastOutputURL == url else { return }
        lastOutputURL = nil
        statusMessage = nil
    }

    func openOutputFolder() {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputDirectory)
    }

    // MARK: - Timers

    private func startTimer() {
        elapsedBeforeActiveSegment = 0
        activeSegmentStartedAt = ProcessInfo.processInfo.systemUptime
        telemetry.elapsed = 0
        timer?.invalidate()
        // The displayed time has second precision; updating once per second avoids
        // relaying out the dock four times as often for no visible benefit.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor [weak self] in
                self?.updateElapsedTime()
            }
        }
    }

    private func updateElapsedTime(
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let activeDuration = activeSegmentStartedAt.map { uptime - $0 } ?? 0
        telemetry.elapsed = max(0, elapsedBeforeActiveSegment + activeDuration)
    }

    private func freezeElapsedTime(
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        updateElapsedTime(at: uptime)
        elapsedBeforeActiveSegment = telemetry.elapsed
        activeSegmentStartedAt = nil
    }

    private func stopTimer() {
        freezeElapsedTime()
        timer?.invalidate()
        timer = nil
        activeSegmentStartedAt = nil
        elapsedBeforeActiveSegment = 0
    }

    // MARK: - Microphone preflight

    private func restartPreflightMicMonitoring(force: Bool = false) {
        guard !recordingState.isActive else { return }
        guard permissions.microphoneGranted, selectedMic != nil else {
            telemetry.microphoneLevel = .silent
            telemetry.microphoneHealth = .unavailable
            isPreflightMicRunning = false
            preflightMicMonitor.requestStop()
            return
        }

        // Device refreshes fire from several sources at once (hot-plug, screen change,
        // app activation). Reopening the input each time audibly re-routes Bluetooth
        // headsets, so only restart when the selection actually changed.
        if !force, isPreflightMicRunning, preflightMicDeviceID == selectedMicID {
            return
        }
        isPreflightMicRunning = true
        preflightMicDeviceID = selectedMicID

        preflightMicError = nil
        telemetry.microphoneLevel = .silent
        telemetry.microphoneHealth = .listening
        microphoneMonitorStartedAt = Date()
        lastMicrophoneSampleAt = nil
        lastMicrophoneSignalAt = nil
        lastMeterPublicationAt = nil
        microphoneSignalDetectedSinceStart = false
        microphoneClippingUntil = nil
        preflightMicMonitor.start(deviceID: selectedMicID)
    }

    private func resetAudioHealthTracking() {
        telemetry.microphoneLevel = .silent
        telemetry.systemAudioLevel = .silent
        microphoneMonitorStartedAt = Date()
        systemMonitorStartedAt = capturesSystemAudio ? Date() : nil
        lastMicrophoneSampleAt = nil
        lastSystemSampleAt = nil
        lastMicrophoneSignalAt = nil
        lastSystemSignalAt = nil
        lastMeterPublicationAt = nil
        microphoneSignalDetectedSinceStart = false
        mixedAudioClippingUntil = nil
        telemetry.mixedAudioIsClipping = false
    }

    // MARK: - Audio metering

    private func receiveAudioLevel(_ source: AudioMeterSource, sample: AudioLevelSample) {
        let now = Date()
        let publishMeter = shouldPublishMeter(at: now)
        switch source {
        case .preflightMicrophone:
            guard !recordingState.isCapturing else { return }
            updateMicrophoneLevel(sample, at: now, publishMeter: publishMeter)
        case .microphone:
            guard recordingState == .recording else { return }
            updateMicrophoneLevel(sample, at: now, publishMeter: publishMeter)
        case .system:
            guard recordingState == .recording else { return }
            let adjusted = sample.applying(gain: systemGain)
            if publishMeter {
                setSystemAudioLevel(adjusted)
            }
            lastSystemSampleAt = now
            if adjusted.rms >= 0.003 || adjusted.peak >= 0.01 {
                lastSystemSignalAt = now
            }
            if adjusted.peak >= 0.98 {
                systemClippingUntil = now.addingTimeInterval(2)
            }
        }
        updateAudioHealth(at: now)
    }

    private func updateMicrophoneLevel(
        _ sample: AudioLevelSample,
        at now: Date,
        publishMeter: Bool
    ) {
        let adjusted = sample.applying(gain: micGain)
        if publishMeter {
            setMicrophoneLevel(adjusted)
        }
        lastMicrophoneSampleAt = now
        preflightMicError = nil
        if adjusted.rms >= 0.003 || adjusted.peak >= 0.01 {
            lastMicrophoneSignalAt = now
            microphoneSignalDetectedSinceStart = true
        }
        if adjusted.peak >= 0.98 {
            microphoneClippingUntil = now.addingTimeInterval(2)
        }
    }

    private func startMeterTimer() {
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                self.updateAudioHealth(at: now)
                // Watch the disk more closely while writing to it.
                let interval: TimeInterval = self.recordingState == .recording ? 3 : 10
                if self.lastDiskRefreshAt.map({ now.timeIntervalSince($0) >= interval }) ?? true {
                    self.refreshDiskCapacity()
                    self.stopIfDiskIsCriticallyLow()
                }
            }
        }
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// A full disk makes `AVAssetWriter` fail, which loses the tail of the recording.
    /// Stopping cleanly a little early keeps the file playable.
    private func stopIfDiskIsCriticallyLow() {
        guard stopsWhenDiskIsLow,
              recordingState == .recording || recordingState == .paused,
              let available = availableDiskBytes,
              available < lowDiskAbortBytes
        else { return }

        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        errorMessage = "Stopped recording — only \(formatter.string(fromByteCount: available)) of disk space is left."
        Task { [weak self] in
            await self?.stopRecording(statusOverride: "Recording stopped to protect the file — disk almost full.")
        }
    }

    private func shouldPublishMeter(at now: Date) -> Bool {
        guard lastMeterPublicationAt.map({ now.timeIntervalSince($0) >= 0.25 }) ?? true else {
            return false
        }
        lastMeterPublicationAt = now
        return true
    }

    private func updateAudioHealth(at now: Date) {
        setMixedAudioClipping(mixedAudioClippingUntil.map { $0 > now } ?? false)
        if lastMicrophoneSampleAt.map({ now.timeIntervalSince($0) > 0.35 }) == true {
            setMicrophoneLevel(.silent)
        }
        if lastSystemSampleAt.map({ now.timeIntervalSince($0) > 0.35 }) == true {
            setSystemAudioLevel(.silent)
        }

        let microphoneHealth: AudioSignalHealth
        if recordingState == .paused || micGain <= 0.001 {
            microphoneHealth = .inactive
        } else if !permissions.microphoneGranted || selectedMic == nil || preflightMicError != nil {
            microphoneHealth = .unavailable
        } else if microphoneClippingUntil.map({ $0 > now }) == true {
            microphoneHealth = .clipping
        } else if let started = microphoneMonitorStartedAt, now.timeIntervalSince(started) < 2 {
            microphoneHealth = .listening
        } else if lastMicrophoneSampleAt.map({ now.timeIntervalSince($0) > 1.5 }) ?? true {
            microphoneHealth = .unavailable
        } else if recordingState == .recording,
                  lastMicrophoneSignalAt.map({ now.timeIntervalSince($0) > 8 }) ?? true
        {
            microphoneHealth = .silent
        } else if !recordingState.isCapturing, !microphoneSignalDetectedSinceStart {
            microphoneHealth = .silent
        } else {
            microphoneHealth = .healthy
        }
        setMicrophoneHealth(microphoneHealth)

        let systemAudioHealth: AudioSignalHealth
        if !capturesSystemAudio || systemGain <= 0.001 || recordingState != .recording {
            systemAudioHealth = .inactive
        } else if systemClippingUntil.map({ $0 > now }) == true {
            systemAudioHealth = .clipping
        } else if let started = systemMonitorStartedAt, now.timeIntervalSince(started) < 3 {
            systemAudioHealth = .listening
        } else if lastSystemSignalAt.map({ now.timeIntervalSince($0) > 6 }) ?? true {
            systemAudioHealth = .silent
        } else {
            systemAudioHealth = .healthy
        }
        setSystemAudioHealth(systemAudioHealth)
    }

    private func setMicrophoneLevel(_ level: AudioLevelSample) {
        guard telemetry.microphoneLevel != level else { return }
        telemetry.microphoneLevel = level
    }

    private func setSystemAudioLevel(_ level: AudioLevelSample) {
        guard telemetry.systemAudioLevel != level else { return }
        telemetry.systemAudioLevel = level
    }

    private func setMicrophoneHealth(_ health: AudioSignalHealth) {
        guard telemetry.microphoneHealth != health else { return }
        telemetry.microphoneHealth = health
    }

    private func setSystemAudioHealth(_ health: AudioSignalHealth) {
        guard telemetry.systemAudioHealth != health else { return }
        telemetry.systemAudioHealth = health
    }

    private func setMixedAudioClipping(_ isClipping: Bool) {
        guard telemetry.mixedAudioIsClipping != isClipping else { return }
        telemetry.mixedAudioIsClipping = isClipping
    }

    private func refreshDiskCapacity() {
        let moviesDirectory = outputDirectory.deletingLastPathComponent()
        let volumeURL = FileManager.default.fileExists(atPath: moviesDirectory.path)
            ? moviesDirectory
            : URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        do {
            let values = try volumeURL.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ])
            if let capacity = values.volumeAvailableCapacityForImportantUsage {
                availableDiskBytes = capacity
            } else if let capacity = values.volumeAvailableCapacity {
                availableDiskBytes = Int64(capacity)
            } else {
                availableDiskBytes = nil
            }
        } catch {
            availableDiskBytes = nil
        }
        lastDiskRefreshAt = Date()
    }
}
