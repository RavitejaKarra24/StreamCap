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
    @Published private(set) var hotKeyBindings: [GlobalHotKeyCenter.Action: HotKeyBinding] = [:]
    /// Only the shortcuts the OS actually granted. A combination another app owns is
    /// in `hotKeyBindings` but missing here.
    @Published private(set) var activeHotKeys: [GlobalHotKeyCenter.Action: HotKeyBinding] = [:]

    @Published var captureTargetKind: CaptureTargetKind = .display
    @Published var displays: [DisplayChoice] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var windows: [WindowChoice] = []
    @Published var selectedWindowID: CGWindowID?
    @Published var captureRegion: CaptureRegion?
    @Published var cameras: [CameraChoice] = []
    @Published var mics: [MicChoice] = []
    @Published var selectedMicID: String?

    @Published var systemGain: Double = 1.0
    @Published var micGain: Double = 1.0
    @Published var capturesSystemAudio = true
    @Published var capturesMicrophone = true
    @Published var reducesMicNoise = false
    /// On by default: without it, anything playing through the speakers is picked up
    /// again by the microphone and lands in the recording a second time, as an echo.
    @Published var cancelsEcho = true
    @Published var showsCursor = true
    @Published var fps: Int = 24
    @Published var captureQuality: CaptureQuality = .high
    @Published var videoCodec: VideoCodecOption = .h264
    @Published var countdownDuration: CountdownDuration = .threeSeconds
    @Published var hidesWindowWhileRecording = false
    @Published var stopsWhenDiskIsLow = true

    /// Post-recording polish. Off by default: it costs a render pass, and StreamCap's
    /// defining property is that the file is finished the moment you stop.
    @Published var polishEnabled = false
    @Published var polishAutoZoom = true
    @Published var polishZoomStrength: Double = ZoomPlan.defaultScale
    @Published var polishClickHighlights = true
    @Published var polishMotionBlur = true
    @Published var polishBackground: PolishBackground = .gradientBlue
    @Published var polishPadding: Double = 0.05
    @Published var polishShadow = true
    @Published var polishSpeed: Double = 1
    /// 0…1 while a render or export is running, `nil` otherwise.
    @Published private(set) var renderProgress: Double?
    /// What that job is, for the progress row: "Polishing…", "Building GIF…".
    @Published private(set) var renderTitle = ""

    var polishSettings: PolishSettings {
        PolishSettings(
            autoZoom: polishAutoZoom,
            zoomStrength: polishZoomStrength,
            clickHighlights: polishClickHighlights,
            motionBlur: polishMotionBlur,
            background: polishPadding > 0.001 ? polishBackground : .none,
            padding: polishPadding,
            cornerRadius: polishPadding > 0.001 ? 14 : 0,
            shadow: polishShadow && polishPadding > 0.001,
            deviceFrame: false,
            speed: polishSpeed,
            trimStart: nil,
            trimEnd: nil
        )
    }

    @Published var cameraShape: CameraShape = .circle
    @Published var cameraLayout: CameraLayout = .floating
    @Published var tileSize: Double = 220
    @Published var mirrorCamera = true

    let permissions = PermissionMonitor()
    let cameraManager = CameraManager()
    let overlay = CameraOverlayController()
    private let countdownOverlay = CountdownOverlayController()
    private let regionSelection = RegionSelectionController()
    private let cursorTracker = CursorTracker()
    private var activeRenderer: PostRenderer?
    private var gifExport: Task<Int, Error>?
    private let recorder = ScreenRecorder()
    private let preferences = Preferences()
    private lazy var preflightMicMonitor = PreflightMicMonitor(
        onLevel: { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.receiveAudioLevel(.preflightMicrophone, sample: sample)
            }
        },
        onError: { [weak self] error in
            Task { @MainActor [weak self] in
                self?.isPreflightMicRunning = false
                self?.preflightMicError = error.localizedDescription
                self?.telemetry.microphoneHealth = .unavailable
            }
        }
    )

    private var timer: Timer?
    private var meterTimer: Timer?
    private var countdownTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var activeRecordingURL: URL?
    private var activeSegmentStartedAt: TimeInterval?
    private var elapsedBeforeActiveSegment: TimeInterval = 0
    private var microphoneMonitorStartedAt: Date?
    private var systemMonitorStartedAt: Date?
    private var lastMicrophoneSampleAt: Date?
    private var lastSystemSampleAt: Date?
    private var lastMicrophoneSignalAt: Date?
    private var lastSystemSignalAt: Date?
    private var lastMicrophoneMeterPublicationAt: Date?
    private var lastSystemMeterPublicationAt: Date?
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

    /// The display a saved region was drawn on, or `nil` once that monitor is gone.
    var regionDisplay: DisplayChoice? {
        guard let captureRegion else { return nil }
        return displays.first(where: { $0.id == captureRegion.displayID })
    }

    /// Pixel dimensions of whatever is currently targeted.
    var targetPixelSize: (width: Int, height: Int)? {
        switch captureTargetKind {
        case .display:
            return selectedDisplay.map { ($0.width, $0.height) }
        case .window:
            return selectedWindow.map { ($0.width, $0.height) }
        case .region:
            // Resolving the display is what makes an orphaned region — one drawn on a
            // monitor that has since been unplugged — read as "no target" rather than
            // silently recording the wrong screen.
            guard let region = captureRegion, regionDisplay != nil else { return nil }
            let scale = NSScreen.screens
                .first(where: { $0.displayID == region.displayID })?
                .backingScaleFactor ?? 2
            return region.pixelSize(scale: scale)
        }
    }

    var targetName: String? {
        switch captureTargetKind {
        case .display: return selectedDisplay?.name
        case .window: return selectedWindow?.displayName
        // A region whose display went away has a summary to show in the card, but it is
        // not a usable target — returning it here would render as "… ready".
        case .region: return regionDisplay == nil ? nil : regionSummary
        }
    }

    /// The recorded area in AppKit points — what a pinned camera tile is placed
    /// against, and what the compositor measures the tile's offset from.
    var targetAppKitFrame: CGRect? {
        switch captureTargetKind {
        case .display: return selectedDisplay?.appKitFrame
        case .window: return selectedWindow?.appKitFrame
        case .region: return regionDisplay == nil ? nil : captureRegion?.appKitFrame
        }
    }

    /// Human-readable description of the saved region, or `nil` when none is set.
    var regionSummary: String? {
        guard captureRegion != nil else { return nil }
        guard let display = regionDisplay, let size = targetPixelSize else {
            return "Region is on a display that is no longer connected"
        }
        return "Region \(size.width)×\(size.height) on \(display.name)"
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
        return "\(ByteCountFormatter.diskSpace.string(fromByteCount: availableDiskBytes)) available"
    }

    var canStartRecording: Bool {
        permissions.screenGranted
            && (!capturesMicrophone || (permissions.microphoneGranted && selectedMic != nil))
            && hasCaptureTarget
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
        //
        // The outer closure then unwraps before spawning the `Task`, so the task
        // captures an immutable `self` instead of the mutable weak binding. Several of
        // these callbacks are `@Sendable`, and reading a mutable capture from inside a
        // task is rejected by the toolchain CI builds on. The strong reference only
        // lives for the duration of one task, so the cycle stays broken.
        recorder.onError = { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                self.handleRecorderError(error)
            }
        }
        recorder.onAudioLevel = { [weak self] source, sample in
            guard let self else { return }
            Task { @MainActor in
                self.receiveAudioLevel(source, sample: sample)
            }
        }
        recorder.onMixedAudioClipping = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.mixedAudioClippingUntil = Date().addingTimeInterval(2)
                self.telemetry.mixedAudioIsClipping = true
            }
        }
        recorder.onWriterFailure = { [weak self] message in
            guard let self else { return }
            Task { @MainActor in
                guard self.recordingState.isCapturing else { return }
                self.errorMessage = "Recording stopped: \(message)"
                await self.stopRecording(statusOverride: "Recording stopped — the file could not be written.")
            }
        }

        // Live gain updates while recording. DispatchQueue.main keeps firing during
        // slider drags (RunLoop.main only runs in `.default` mode, not `.eventTracking`).
        Publishers.CombineLatest($systemGain, $micGain)
            .debounce(for: .milliseconds(40), scheduler: DispatchQueue.main)
            .sink { [weak self] system, mic in
                self?.recorder.updateGains(system: Float(system), mic: Float(mic))
            }
            .store(in: &cancellables)

        Publishers.CombineLatest3($cameraShape, $tileSize, $mirrorCamera)
            .combineLatest(cameraManager.$aspectRatio)
            .sink { [weak self] shapeSizeMirror, aspect in
                guard let self else { return }
                let (shape, size, mirror) = shapeSizeMirror
                self.overlay.configure(shape: shape, tileSize: CGFloat(size), mirror: mirror, aspectRatio: aspect)
                self.overlay.sync()
            }
            .store(in: &cancellables)

        // A pinned tile is measured against the recorded area, so it has to be
        // re-placed when the layout, the tile size, or the target itself changes.
        // Deliver asynchronously so `@Published`'s `willSet` has finished updating `self.*`.
        Publishers.CombineLatest4($cameraLayout, $tileSize, $captureTargetKind, $cameraShape)
            .combineLatest(Publishers.CombineLatest3($selectedDisplayID, $selectedWindowID, $captureRegion))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.overlay.applyLayout(self.cameraLayout, contentFrame: self.targetAppKitFrame)
            }
            .store(in: &cancellables)

        // `bootstrap()` calls `handleModeChange(mode)` once permissions are refreshed.
        $mode
            .dropFirst()
            .sink { [weak self] mode in
                self?.handleModeChange(mode)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest($selectedMicID, $capturesMicrophone)
            .removeDuplicates { $0 == $1 }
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
        cameraLayout = preferences.decode(.cameraLayout, default: cameraLayout)
        fps = preferences.int(.fps, default: fps)
        showsCursor = preferences.bool(.showsCursor, default: showsCursor)
        capturesSystemAudio = preferences.bool(.capturesSystemAudio, default: capturesSystemAudio)
        capturesMicrophone = preferences.bool(.capturesMicrophone, default: capturesMicrophone)
        reducesMicNoise = preferences.bool(.reducesMicNoise, default: reducesMicNoise)
        cancelsEcho = preferences.bool(.cancelsEcho, default: cancelsEcho)
        polishEnabled = preferences.bool(.polishEnabled, default: polishEnabled)
        polishAutoZoom = preferences.bool(.polishAutoZoom, default: polishAutoZoom)
        polishClickHighlights = preferences.bool(.polishClickHighlights, default: polishClickHighlights)
        polishMotionBlur = preferences.bool(.polishMotionBlur, default: polishMotionBlur)
        polishShadow = preferences.bool(.polishShadow, default: polishShadow)
        polishBackground = preferences.decode(.polishBackground, default: polishBackground)
        polishZoomStrength = min(max(preferences.double(.polishZoomStrength, default: polishZoomStrength), 1.2), 2.5)
        polishPadding = min(max(preferences.double(.polishPadding, default: polishPadding), 0), 0.2)
        polishSpeed = min(max(preferences.double(.polishSpeed, default: polishSpeed), 0.5), 3)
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
        if let displayID = preferences.string(.regionDisplayID).flatMap(UInt32.init),
           let x = preferences.optionalDouble(.regionX),
           let y = preferences.optionalDouble(.regionY),
           let width = preferences.optionalDouble(.regionWidth),
           let height = preferences.optionalDouble(.regionHeight)
        {
            let restored = CaptureRegion(
                displayID: displayID,
                appKitFrame: CGRect(x: x, y: y, width: width, height: height)
            )
            // A hand-edited or stale domain could hold a degenerate rect; treat anything
            // too small as "no region" rather than starting a doomed recording.
            captureRegion = restored.isUsable ? restored : nil
        }
        for action in GlobalHotKeyCenter.Action.allCases {
            let stored = preferences.string(preferenceKey(for: action)).flatMap(HotKeyBinding.init(storageString:))
            hotKeyBindings[action] = stored ?? action.defaultBinding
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
        persist($cameraLayout) { $0.set($1, for: .cameraLayout) }
        persist($fps) { $0.set($1, for: .fps) }
        persist($showsCursor) { $0.set($1, for: .showsCursor) }
        persist($capturesSystemAudio) { $0.set($1, for: .capturesSystemAudio) }
        persist($capturesMicrophone) { $0.set($1, for: .capturesMicrophone) }
        persist($reducesMicNoise) { $0.set($1, for: .reducesMicNoise) }
        persist($cancelsEcho) { $0.set($1, for: .cancelsEcho) }
        persist($polishEnabled) { $0.set($1, for: .polishEnabled) }
        persist($polishAutoZoom) { $0.set($1, for: .polishAutoZoom) }
        persist($polishClickHighlights) { $0.set($1, for: .polishClickHighlights) }
        persist($polishMotionBlur) { $0.set($1, for: .polishMotionBlur) }
        persist($polishShadow) { $0.set($1, for: .polishShadow) }
        persist($polishBackground) { $0.set($1, for: .polishBackground) }
        persist($polishZoomStrength) { $0.set($1, for: .polishZoomStrength) }
        persist($polishPadding) { $0.set($1, for: .polishPadding) }
        persist($polishSpeed) { $0.set($1, for: .polishSpeed) }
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
        recordings.refresh(in: outputDirectory, excluding: activeRecordingURL)
        handleModeChange(mode)
    }

    func refreshPreflight() async {
        await permissions.refresh()
        await refreshDevices()
        refreshDiskCapacity()
        recordings.refresh(in: outputDirectory, excluding: activeRecordingURL)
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
        if mode == .streaming, permissions.cameraGranted, selectedCamera != nil, !cameraManager.isRunning {
            cameraManager.start()
            overlay.sync()
        }
        overlay.applyLayout(cameraLayout, contentFrame: targetAppKitFrame)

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

    /// Opens the drag-to-select overlay and keeps whatever comes back. Canceling
    /// leaves the previous region alone rather than clearing it.
    func selectCaptureRegion() async {
        guard !recordingState.isActive else { return }
        let picked = await regionSelection.selectRegion(initial: captureRegion)
        activateControlPanel()
        guard let picked, picked.isUsable else { return }
        captureRegion = picked
        captureTargetKind = .region
        preferences.set(String(picked.displayID), for: .regionDisplayID)
        preferences.set(Double(picked.appKitFrame.origin.x), for: .regionX)
        preferences.set(Double(picked.appKitFrame.origin.y), for: .regionY)
        preferences.set(Double(picked.appKitFrame.width), for: .regionWidth)
        preferences.set(Double(picked.appKitFrame.height), for: .regionHeight)
        errorMessage = nil
        statusMessage = regionSummary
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

    /// Brings the tile's look and placement up to date with the current settings.
    private func prepareOverlay() {
        overlay.configure(
            shape: cameraShape,
            tileSize: CGFloat(tileSize),
            mirror: mirrorCamera,
            aspectRatio: cameraManager.aspectRatio
        )
        overlay.applyLayout(cameraLayout, contentFrame: targetAppKitFrame)
    }

    func handleModeChange(_ mode: CaptureMode) {
        switch mode {
        case .screenOnly:
            overlay.hide()
            cameraManager.stop()
        case .streaming:
            cameraManager.refreshDevices(preferring: desiredCameraID)
            cameras = cameraManager.devices
            prepareOverlay()
            if permissions.cameraGranted {
                cameraManager.start()
                overlay.show()
            } else {
                // Still place the tile shell without starting the camera yet; camera
                // fills in once allowed.
                overlay.show(startCamera: false)
                Task { [weak self] in
                    await self?.permissions.request(.camera)
                    guard let self, self.mode == .streaming, self.permissions.cameraGranted else { return }
                    self.cameraManager.start()
                    self.overlay.show()
                }
            }
        }
    }

    // MARK: - Global shortcuts

    func suspendGlobalHotKeys() {
        GlobalHotKeyCenter.shared.unregister()
    }

    func resumeGlobalHotKeys() {
        installGlobalHotKeys()
    }

    private func installGlobalHotKeys() {
        GlobalHotKeyCenter.shared.register(bindings: hotKeyBindings) { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecording: self.toggleRecording()
            case .togglePause: self.togglePause()
            }
        }
        activeHotKeys = GlobalHotKeyCenter.shared.activeBindings
    }

    /// Display text for a shortcut, or `nil` when the OS refused it — so no menu item
    /// or hint ever advertises a key combination that does nothing.
    func hotKeyLabel(for action: GlobalHotKeyCenter.Action) -> String? {
        activeHotKeys[action]?.displayName
    }

    /// Rebinds one shortcut and re-registers both, because Carbon has no way to
    /// replace a single hot key without tearing the handler down.
    func setHotKey(_ binding: HotKeyBinding, for action: GlobalHotKeyCenter.Action) {
        guard binding.isValid else { return }
        // Two actions on the same combination would leave one permanently dead.
        for (other, existing) in hotKeyBindings
        where other != action && existing.keyCode == binding.keyCode
            && existing.modifiers == binding.modifiers
        {
            errorMessage = "\(binding.displayName) is already used for \(other.title.lowercased())."
            return
        }
        hotKeyBindings[action] = binding
        preferences.set(binding.storageString, for: preferenceKey(for: action))
        installGlobalHotKeys()
        if activeHotKeys[action] == nil {
            errorMessage = "Another app already owns \(binding.displayName). Pick a different combination."
        } else {
            errorMessage = nil
            statusMessage = "\(action.title) is now \(binding.displayName)."
        }
    }

    func resetHotKey(for action: GlobalHotKeyCenter.Action) {
        let binding = action.defaultBinding
        for (other, existing) in hotKeyBindings
        where other != action && existing.keyCode == binding.keyCode
            && existing.modifiers == binding.modifiers
        {
            errorMessage = "\(binding.displayName) is already used for \(other.title.lowercased())."
            return
        }
        hotKeyBindings[action] = binding
        preferences.set(nil, for: preferenceKey(for: action))
        installGlobalHotKeys()
        if activeHotKeys[action] == nil {
            errorMessage = "Another app already owns \(binding.displayName). Pick a different combination."
        } else {
            errorMessage = nil
        }
    }

    private func preferenceKey(for action: GlobalHotKeyCenter.Action) -> Preferences.Key {
        switch action {
        case .toggleRecording: return .hotKeyToggleRecording
        case .togglePause: return .hotKeyTogglePause
        }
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
            // The cursor track has to skip paused spans for the same reason the
            // recorder's timestamps do, or every event after a pause is late.
            cursorTracker.pause()
            freezeElapsedTime(at: pauseBoundary)
            recordingState = .paused
            telemetry.microphoneLevel = .silent
            telemetry.systemAudioLevel = .silent
            telemetry.microphoneHealth = .inactive
            telemetry.systemAudioHealth = .inactive
            statusMessage = "Recording paused."
        case .paused:
            guard let resumeBoundary = recorder.resume() else { return }
            cursorTracker.resume()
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
        guard !recordingState.isActive else { return }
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
            startTask = Task { [weak self] in
                guard let self else { return }
                await self.startRecording()
            }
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
            let task = Task { [weak self] in
                guard let self else { return }
                await self.startRecording()
            }
            startTask = task
            await task.value
        }
    }

    /// Where the countdown HUD belongs — the recorded display, or the display holding
    /// the recorded window.
    private var countdownDisplayID: CGDirectDisplayID? {
        switch captureTargetKind {
        case .display:
            return selectedDisplay?.id
        case .region:
            return captureRegion?.displayID ?? selectedDisplay?.id
        case .window:
            guard let frame = selectedWindow?.appKitFrame else { return selectedDisplay?.id }
            return NSScreen.screens.first { $0.frame.intersects(frame) }?.displayID
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownOverlay.hide()
        recordingState = .idle
        statusMessage = "Countdown canceled."
        restartPreflightMicMonitoring()
    }

    func startRecording() async {
        defer { startTask = nil }
        recordingState = .starting
        errorMessage = nil
        statusMessage = nil
        await permissions.refresh()
        if Task.isCancelled { cancelRecordingStart(); return }
        refreshDiskCapacity()

        guard permissions.screenGranted else {
            failRecordingStart("Screen & System Audio permission is required.")
            return
        }
        guard !capturesMicrophone || permissions.microphoneGranted else {
            failRecordingStart("Microphone permission is required.")
            return
        }
        guard !capturesMicrophone || selectedMic != nil else {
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
        case .region:
            guard let region = captureRegion, region.isUsable else {
                failRecordingStart("Draw a region to record first.")
                return
            }
            guard let display = regionDisplay else {
                failRecordingStart("The display that region was drawn on is no longer connected. Pick a new region.")
                return
            }
            target = .region(
                display.scDisplay,
                sourceRect: region.sourceRect(displayAppKitFrame: display.appKitFrame)
            )
            // The compositor positions the camera tile against whatever is being
            // recorded, so for a region that is the region itself — not the display.
            contentFrame = region.appKitFrame
        case .window:
            // Re-resolve: the chosen window may have closed while the panel sat open.
            // Pin the intended ID first — `refreshWindows` falls back to the first
            // window when a selection disappears, and silently recording a different
            // app's window is far worse than refusing to start.
            let intendedWindowID = selectedWindowID
            await refreshWindows()
            if Task.isCancelled { cancelRecordingStart(); return }
            guard let window = windows.first(where: { $0.id == intendedWindowID }) else {
                failRecordingStart("That window is no longer open. Pick another one.")
                return
            }
            target = .window(window.scWindow)
            contentFrame = window.appKitFrame
        }

        guard hasEnoughDiskSpace else {
            let required = ByteCountFormatter.diskSpace.string(fromByteCount: minimumRequiredDiskBytes)
            failRecordingStart("At least \(required) of free disk space is required for this quality.")
            return
        }

        if mode == .streaming {
            if !permissions.cameraGranted {
                await permissions.request(.camera)
                if Task.isCancelled { cancelRecordingStart(); return }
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
            prepareOverlay()
            overlay.show()
            // Give the camera a moment to produce a first frame before recording.
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { cancelRecordingStart(); return }
        }

        await preflightMicMonitor.stopAndWait()
        isPreflightMicRunning = false
        if Task.isCancelled { cancelRecordingStart(); return }
        resetAudioHealthTracking()

        let filename = "StreamCap_\(DateFormatter.recordingFilename.string(from: Date())).mp4"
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
            selectedMicID: capturesMicrophone ? selectedMicID : nil,
            reducesMicNoise: reducesMicNoise,
            cancelsEcho: cancelsEcho,
            outputURL: url,
            compositeCamera: useComposite,
            cameraFrameProvider: useComposite ? { [cameraManager] in cameraManager.latestFrame() } : nil,
            tileLayoutProvider: useComposite ? {
                overlayRef.layoutSnapshot(contentFrame: contentFrame)
            } : nil
        )

        activeRecordingURL = url
        do {
            try await recorder.start(config: config)
            recordingState = .recording
            lastOutputURL = url
            // Tracked for every recording, so polish can be decided afterwards. It is
            // sampled off the main thread and only stored when the pointer moves.
            cursorTracker.start(contentFrame: contentFrame)
            startTimer()
            hideMainWindowIfRequested()
            let micLabel = recorder.activeMicName.isEmpty ? "mic" : recorder.activeMicName
            let audioSources = [capturesSystemAudio ? "system audio" : nil, capturesMicrophone ? micLabel : nil].compactMap { $0 }
            statusMessage = audioSources.isEmpty
                ? "Recording… (screen only)"
                : "Recording… (\(audioSources.joined(separator: " + ")))"
        } catch {
            activeRecordingURL = nil
            recordingState = .failed(error.localizedDescription)
            errorMessage = error.localizedDescription
            stopTimer()
            restartPreflightMicMonitoring()
        }
    }

    private func cancelRecordingStart() {
        activeRecordingURL = nil
        countdownOverlay.hide()
        recordingState = .idle
        statusMessage = nil
        restartPreflightMicMonitoring()
    }

    private func failRecordingStart(_ message: String) {
        activeRecordingURL = nil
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
        guard recordingState == .recording || recordingState == .paused || recordingState == .starting else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if let startTask = self.startTask {
                await startTask.value
            }
            guard self.recordingState == .recording || self.recordingState == .paused else {
                self.recordingState = .failed(message)
                return
            }
            await self.stopRecording(statusOverride: message, finalState: .failed(message))
        }
    }

    /// Coordinates an orderly stop before app termination so `AVAssetWriter.finishWriting`
    /// always flushes to disk before the process exits.
    func prepareForTermination() async {
        if let stopTask {
            await stopTask.value
            return
        }
        if case .countingDown = recordingState {
            cancelCountdown()
            return
        }
        if let startTask {
            startTask.cancel()
            await startTask.value
        }
        if recordingState.isCapturing {
            await stopRecording(statusOverride: "Recording saved before quitting.")
        }
    }

    func stopRecording(statusOverride: String? = nil, finalState: RecordingState = .idle) async {
        if let stopTask {
            await stopTask.value
            return
        }
        guard recordingState.isCapturing else { return }
        let task = Task { @MainActor in
            await performStopRecording(statusOverride: statusOverride, finalState: finalState)
        }
        stopTask = task
        await task.value
        stopTask = nil
    }

    private func performStopRecording(statusOverride: String?, finalState: RecordingState) async {
        recordingState = .stopping
        statusMessage = "Finalizing…"
        let url = await recorder.stop()
        activeRecordingURL = nil
        stopTimer()
        recordingState = finalState
        telemetry.systemAudioLevel = .silent
        telemetry.systemAudioHealth = .inactive
        mixedAudioClippingUntil = nil
        telemetry.mixedAudioIsClipping = false
        showMainWindowIfHidden()
        restartPreflightMicMonitoring()
        refreshDiskCapacity()
        let trackURL: URL?
        if let url {
            trackURL = cursorTracker.finish(movieURL: url)
        } else {
            trackURL = nil
            cursorTracker.stop()
        }

        if let url {
            lastOutputURL = url
            statusMessage = statusOverride ?? "Saved \(url.lastPathComponent)"
        } else {
            statusMessage = statusOverride ?? "Recording stopped."
        }
        recordings.refresh(in: outputDirectory, excluding: activeRecordingURL)

        // The recording is already safe on disk at this point. Polishing produces a
        // second file and can fail without costing anything.
        if finalState == .idle, polishEnabled, let url, trackURL != nil, statusOverride == nil {
            await polish(url)
        }
    }

    // MARK: - Post-recording polish

    /// Renders a polished copy alongside the original.
    ///
    /// Never touches the source file: the recording is the thing that cannot be
    /// redone, and a render is always repeatable.
    func polish(_ source: URL) async {
        let settings = polishSettings
        guard !settings.isNoOp else {
            statusMessage = "Nothing to polish — switch on at least one effect under Cinematic polish."
            return
        }
        await render(source, settings: settings, suffix: "polished", title: "Polishing…", done: "Polished")
    }

    /// Writes a copy cut down to `range` (seconds on the source's timeline), with the
    /// current polish effects applied too when `applyingPolish` is set.
    func trim(_ source: URL, to range: ClosedRange<Double>, applyingPolish: Bool) async {
        var settings = applyingPolish ? polishSettings : .disabled
        settings.trimStart = range.lowerBound
        settings.trimEnd = range.upperBound
        // A polished trim has its effects baked in. A plain one is a shorter original,
        // so it gets a matching pointer track and can still be polished later.
        let bakesEffects = settings.changesVideo
        let destination = await render(
            source,
            settings: settings,
            suffix: bakesEffects ? "trimmed.polished" : "trimmed",
            title: "Trimming…",
            done: "Trimmed"
        )
        if let destination, !bakesEffects, let track = CursorTrackFile.load(for: source) {
            try? track.trimmed(from: range.lowerBound, to: range.upperBound).write(for: destination)
        }
    }

    /// Runs one `PostRenderer` job and reports on it. Returns the new file, or `nil`
    /// if nothing was written.
    @discardableResult
    private func render(
        _ source: URL,
        settings: PolishSettings,
        suffix: String,
        title: String,
        done: String
    ) async -> URL? {
        guard renderProgress == nil else {
            statusMessage = "Another export is still running."
            return nil
        }

        let destination = source
            .deletingPathExtension()
            .appendingPathExtension("\(suffix).mp4")

        let renderer = PostRenderer()
        activeRenderer = renderer
        renderProgress = 0
        renderTitle = title
        statusMessage = "\(title.dropLast()) \(source.lastPathComponent)…"

        var result: URL?
        do {
            try await renderer.render(
                source: source,
                destination: destination,
                track: CursorTrackFile.load(for: source),
                settings: settings,
                codec: videoCodec,
                progress: progressSink()
            )
            statusMessage = "\(done) \(destination.lastPathComponent)"
            lastOutputURL = destination
            result = destination
        } catch PostRenderer.RenderError.cancelled {
            statusMessage = "Cancelled. The original recording is untouched."
        } catch {
            // The original is still on disk and still playable, so this is a warning.
            errorMessage = "\(title.dropLast()) failed: \(error.localizedDescription). The original is unchanged."
        }

        activeRenderer = nil
        renderProgress = nil
        recordings.refresh(in: outputDirectory)
        return result
    }

    /// The music mix runs inside an export session with no cancel path wired up.
    var canCancelRender: Bool { activeRenderer != nil || gifExport != nil }

    /// Stops whichever render or GIF export is running.
    func cancelPolishing() {
        activeRenderer?.cancel()
        gifExport?.cancel()
    }

    /// A progress callback for a render or export.
    ///
    /// The renderer reports once per frame from its own queue. Publishing each of
    /// those would re-evaluate the control panel 24–60 times a second for a number
    /// that is displayed as a whole percentage, so only about ten a second get through.
    private func progressSink() -> @Sendable (Double) -> Void {
        let throttle = ProgressThrottle()
        return { [weak self] value in
            guard throttle.shouldPublish(value) else { return }
            Task { @MainActor [weak self] in
                // A late update must not bring the progress row back after the job ended.
                guard let self, self.renderProgress != nil else { return }
                self.renderProgress = value
            }
        }
    }

    // MARK: - Extra exports

    /// Writes an animated GIF beside the recording. Useful for READMEs and issues,
    /// where an MP4 shows a play button and a GIF just plays.
    func exportGIF(from source: URL) async {
        guard renderProgress == nil else { return }
        let destination = source.deletingPathExtension().appendingPathExtension("gif")
        renderProgress = 0
        renderTitle = "Building GIF…"
        statusMessage = "Building GIF…"
        let progress = progressSink()
        // Its own task so Cancel can reach it; detached so decoding stays off the
        // main actor.
        let export = Task.detached(priority: .userInitiated) {
            try await GIFExporter.export(source: source, destination: destination, progress: progress)
        }
        gifExport = export
        do {
            let frames = try await export.value
            statusMessage = "Saved \(destination.lastPathComponent) (\(frames) frames)"
            lastOutputURL = destination
        } catch GIFExporter.ExportError.cancelled {
            statusMessage = "GIF export cancelled."
        } catch {
            errorMessage = "Could not build the GIF: \(error.localizedDescription)"
        }
        gifExport = nil
        renderProgress = nil
        recordings.refresh(in: outputDirectory)
    }

    /// Asks for an audio file and lays it under the recording.
    func addBackgroundMusic(to source: URL) async {
        guard renderProgress == nil else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a music track to play under this recording."
        panel.prompt = "Add Music"
        guard panel.runModal() == .OK, let music = panel.url else { return }

        let destination = source
            .deletingPathExtension()
            .appendingPathExtension("music")
            .appendingPathExtension("mp4")

        renderProgress = 0
        renderTitle = "Adding music…"
        statusMessage = "Adding music…"
        do {
            try await MusicMixer.mix(video: source, music: music, destination: destination)
            statusMessage = "Saved \(destination.lastPathComponent)"
            lastOutputURL = destination
        } catch {
            errorMessage = "Could not add the music: \(error.localizedDescription)"
        }
        renderProgress = nil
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
        // relaying out the dock four times as often for no visible benefit. Use `.common`
        // mode so the clock keeps ticking while menus or sliders are open.
        let elapsedTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateElapsedTime()
            }
        }
        timer = elapsedTimer
        RunLoop.main.add(elapsedTimer, forMode: .common)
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
        guard capturesMicrophone, permissions.microphoneGranted, selectedMic != nil else {
            telemetry.microphoneLevel = .silent
            telemetry.microphoneHealth = capturesMicrophone ? .unavailable : .inactive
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
        lastMicrophoneMeterPublicationAt = nil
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
        lastMicrophoneMeterPublicationAt = nil
        lastSystemMeterPublicationAt = nil
        microphoneSignalDetectedSinceStart = false
        mixedAudioClippingUntil = nil
        telemetry.mixedAudioIsClipping = false
    }

    // MARK: - Audio metering

    private func receiveAudioLevel(_ source: AudioMeterSource, sample: AudioLevelSample) {
        let now = Date()
        switch source {
        case .preflightMicrophone:
            guard capturesMicrophone, !recordingState.isCapturing else { return }
            let publishMeter = shouldPublishMeter(last: &lastMicrophoneMeterPublicationAt, at: now)
            updateMicrophoneLevel(sample, at: now, publishMeter: publishMeter)
        case .microphone:
            guard recordingState == .recording else { return }
            let publishMeter = shouldPublishMeter(last: &lastMicrophoneMeterPublicationAt, at: now)
            updateMicrophoneLevel(sample, at: now, publishMeter: publishMeter)
        case .system:
            guard recordingState == .recording else { return }
            let publishMeter = shouldPublishMeter(last: &lastSystemMeterPublicationAt, at: now)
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
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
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

        errorMessage = "Stopped recording — only \(ByteCountFormatter.diskSpace.string(fromByteCount: available)) of disk space is left."
        Task { [weak self] in
            await self?.stopRecording(statusOverride: "Recording stopped to protect the file — disk almost full.")
        }
    }

    private func shouldPublishMeter(last: inout Date?, at now: Date) -> Bool {
        guard last.map({ now.timeIntervalSince($0) >= 0.25 }) ?? true else {
            return false
        }
        last = now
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
        if !capturesMicrophone || recordingState == .paused || micGain <= 0.001 {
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

private extension ByteCountFormatter {
    /// Free-space figures: GB or MB, counted the way Finder does.
    static let diskSpace: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        return formatter
    }()
}

private extension DateFormatter {
    static let recordingFilename: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }()
}

/// Lets at most one progress value through every tenth of a second, plus the last.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPublished: TimeInterval = 0

    func shouldPublish(_ value: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard value >= 1 || now - lastPublished >= 0.1 else { return false }
        lastPublished = now
        return true
    }
}
