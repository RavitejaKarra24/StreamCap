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
    @Published private(set) var preflightMicError: String?
    @Published private(set) var availableDiskBytes: Int64?

    @Published var displays: [DisplayChoice] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var cameras: [CameraChoice] = []
    @Published var mics: [MicChoice] = []
    @Published var selectedMicID: String?

    @Published var systemGain: Double = 1.0
    @Published var micGain: Double = 1.0
    @Published var capturesSystemAudio = true
    @Published var showsCursor = true
    @Published var fps: Int = 24
    @Published var captureQuality: CaptureQuality = .high
    @Published var countdownDuration: CountdownDuration = .threeSeconds

    @Published var cameraShape: CameraShape = .circle
    @Published var tileSize: Double = 220
    @Published var mirrorCamera = true

    let permissions = PermissionMonitor()
    let cameraManager = CameraManager()
    let overlay = CameraOverlayController()
    private let countdownOverlay = CountdownOverlayController()
    private let recorder = ScreenRecorder()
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
    private var cancellables = Set<AnyCancellable>()

    var selectedDisplay: DisplayChoice? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first
    }

    var selectedMic: MicChoice? {
        guard let selectedMicID else { return nil }
        return mics.first(where: { $0.id == selectedMicID })
    }

    var selectedCamera: CameraChoice? {
        guard let selectedDeviceID = cameraManager.selectedDeviceID else { return nil }
        return cameras.first(where: { $0.id == selectedDeviceID })
    }

    var minimumRequiredDiskBytes: Int64 {
        guard let display = selectedDisplay else { return 1_000_000_000 }
        let output = captureQuality.outputSize(nativeWidth: display.width, nativeHeight: display.height)
        let videoBitsPerSecond = Int64(output.width) * Int64(output.height) * 6
        let audioBitsPerSecond: Int64 = 192_000
        let fiveMinutes = ((videoBitsPerSecond + audioBitsPerSecond) / 8) * 300
        return max(fiveMinutes, 1_000_000_000)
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
            && selectedDisplay != nil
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
        if let savedCountdown = UserDefaults.standard.object(forKey: "countdownDuration") as? Int,
           let duration = CountdownDuration(rawValue: savedCountdown)
        {
            countdownDuration = duration
        }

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

        recorder.onError = { error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Mic open failures are warnings; stream stop errors end the recording.
                let message = error.localizedDescription
                if message.localizedCaseInsensitiveContains("microphone")
                    || message.localizedCaseInsensitiveContains("mic")
                {
                    self.errorMessage = message
                    return
                }
                self.errorMessage = message
                if self.recordingState.isActive {
                    self.recordingState = .failed(message)
                    self.stopTimer()
                    _ = await self.recorder.stop()
                    self.restartPreflightMicMonitoring()
                }
            }
        }
        recorder.onAudioLevel = { source, sample in
            Task { @MainActor [weak self] in
                self?.receiveAudioLevel(source, sample: sample)
            }
        }
        recorder.onMixedAudioClipping = {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mixedAudioClippingUntil = Date().addingTimeInterval(2)
                self.telemetry.mixedAudioIsClipping = true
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

        $countdownDuration
            .dropFirst()
            .sink { duration in
                UserDefaults.standard.set(duration.rawValue, forKey: "countdownDuration")
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.countdownTask?.cancel()
                self?.countdownOverlay.hide()
            }
            .store(in: &cancellables)

        startMeterTimer()
    }

    func bootstrap() async {
        await permissions.refresh()
        // Request camera up-front in stream mode so the tile can appear immediately.
        if mode == .streaming, !permissions.cameraGranted {
            await permissions.request(.camera)
        }
        await refreshDevices()
        refreshDiskCapacity()
        restartPreflightMicMonitoring()
        handleModeChange(mode)
    }

    func refreshPreflight() async {
        await permissions.refresh()
        await refreshDevices()
        refreshDiskCapacity()
        restartPreflightMicMonitoring()
    }

    func refreshDevices() async {
        do {
            displays = try await DisplayEnumerator.loadDisplays()
            if selectedDisplayID == nil || !displays.contains(where: { $0.id == selectedDisplayID }) {
                selectedDisplayID = displays.first?.id
            }
        } catch {
            errorMessage = "Could not list displays: \(error.localizedDescription)"
        }

        cameraManager.refreshDevices()
        cameras = cameraManager.devices

        let micCapture = MicCapture(ring: PCMRingBuffer(capacity: 1024))
        mics = micCapture.availableInputs()
        if selectedMicID == nil {
            selectedMicID = mics.first?.id
        }
        restartPreflightMicMonitoring()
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
                Task {
                    await permissions.request(.camera)
                    if self.permissions.cameraGranted {
                        self.cameraManager.start()
                        self.overlay.show()
                    }
                }
            }
        }
    }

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
                    displayID: selectedDisplay?.id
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
        guard let display = selectedDisplay else {
            failRecordingStart("Select a display to capture.")
            return
        }
        guard selectedMic != nil else {
            failRecordingStart("Select an available microphone.")
            return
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

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let filename = "StreamCap_\(formatter.string(from: Date())).mp4"
        let url = outputDirectory.appendingPathComponent(filename)

        // Exclude ALL StreamCap windows from the display capture — the camera tile is
        // software-composited into frames so recordings never pick up window chrome.
        var exclude = Set<CGWindowID>()
        for window in NSApp.windows {
            exclude.insert(CGWindowID(window.windowNumber))
        }

        let useComposite = mode == .streaming
        let displayPointSize = display.scDisplay.frame.size
        let displayOrigin = display.scDisplay.frame.origin
        let camera = cameraManager
        let overlayRef = overlay

        let config = RecorderConfiguration(
            display: display.scDisplay,
            excludeWindowIDs: exclude,
            includeWindowIDs: [],
            capturesSystemAudio: capturesSystemAudio,
            fps: fps,
            quality: captureQuality,
            showsCursor: showsCursor,
            systemGain: Float(systemGain),
            micGain: Float(micGain),
            selectedMicID: selectedMicID,
            outputURL: url,
            compositeCamera: useComposite,
            cameraFrameProvider: useComposite ? { camera.latestFrame() } : nil,
            tileLayoutProvider: useComposite ? {
                overlayRef.layoutSnapshot(displayOrigin: displayOrigin, displayPointSize: displayPointSize)
            } : nil
        )

        do {
            try await recorder.start(config: config)
            recordingState = .recording
            lastOutputURL = url
            startTimer()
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

    func stopRecording() async {
        recordingState = .stopping
        statusMessage = "Finalizing…"
        let url = await recorder.stop()
        stopTimer()
        recordingState = .idle
        telemetry.systemAudioLevel = .silent
        telemetry.systemAudioHealth = .inactive
        mixedAudioClippingUntil = nil
        telemetry.mixedAudioIsClipping = false
        restartPreflightMicMonitoring()
        refreshDiskCapacity()
        if let url {
            lastOutputURL = url
            statusMessage = "Saved \(url.lastPathComponent)"
        } else {
            statusMessage = "Recording stopped."
        }
    }

    func revealLastOutput() {
        guard let lastOutputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastOutputURL])
    }

    func openOutputFolder() {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputDirectory)
    }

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

    private func restartPreflightMicMonitoring() {
        guard !recordingState.isActive else { return }
        guard permissions.microphoneGranted, selectedMic != nil else {
            telemetry.microphoneLevel = .silent
            telemetry.microphoneHealth = .unavailable
            preflightMicMonitor.requestStop()
            return
        }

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
                if self.lastDiskRefreshAt.map({ now.timeIntervalSince($0) >= 10 }) ?? true {
                    self.refreshDiskCapacity()
                }
            }
        }
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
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
