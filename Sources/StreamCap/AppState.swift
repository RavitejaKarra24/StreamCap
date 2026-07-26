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
    @Published var elapsed: TimeInterval = 0
    @Published var lastOutputURL: URL?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    @Published private(set) var microphoneLevel = AudioLevelSample.silent
    @Published private(set) var systemAudioLevel = AudioLevelSample.silent
    @Published private(set) var microphoneHealth: AudioSignalHealth = .listening
    @Published private(set) var systemAudioHealth: AudioSignalHealth = .inactive
    @Published private(set) var mixedAudioIsClipping = false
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
    @Published var fps: Int = 30
    @Published var captureQuality: CaptureQuality = .native

    @Published var cameraShape: CameraShape = .circle
    @Published var tileSize: Double = 220
    @Published var mirrorCamera = true

    let permissions = PermissionMonitor()
    let cameraManager = CameraManager()
    let overlay = CameraOverlayController()
    private let recorder = ScreenRecorder()
    private lazy var preflightMicMonitor = PreflightMicMonitor(
        onLevel: { [weak self] sample in
            Task { @MainActor in self?.receiveAudioLevel(.preflightMicrophone, sample: sample) }
        },
        onError: { [weak self] error in
            Task { @MainActor in
                self?.preflightMicError = error.localizedDescription
                self?.microphoneHealth = .unavailable
            }
        }
    )

    private var timer: Timer?
    private var meterTimer: Timer?
    private var recordStartedAt: Date?
    private var microphoneMonitorStartedAt: Date?
    private var systemMonitorStartedAt: Date?
    private var lastMicrophoneSampleAt: Date?
    private var lastSystemSampleAt: Date?
    private var lastMicrophoneSignalAt: Date?
    private var lastSystemSignalAt: Date?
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

        recorder.onError = { [weak self] error in
            Task { @MainActor in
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
        recorder.onAudioLevel = { [weak self] source, sample in
            Task { @MainActor in
                self?.receiveAudioLevel(source, sample: sample)
            }
        }
        recorder.onMixedAudioClipping = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.mixedAudioClippingUntil = Date().addingTimeInterval(2)
                self.mixedAudioIsClipping = true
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

        let deviceChanges = Publishers.Merge(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification),
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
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
            Task { await startRecording() }
        case .recording:
            Task { await stopRecording() }
        case .starting, .stopping:
            break
        }
    }

    func startRecording() async {
        errorMessage = nil
        statusMessage = nil
        await permissions.refresh()
        refreshDiskCapacity()

        guard permissions.screenGranted else {
            errorMessage = "Screen & System Audio permission is required."
            return
        }
        guard permissions.microphoneGranted else {
            errorMessage = "Microphone permission is required."
            return
        }
        guard let display = selectedDisplay else {
            errorMessage = "Select a display to capture."
            return
        }
        guard selectedMic != nil else {
            errorMessage = "Select an available microphone."
            return
        }
        guard hasEnoughDiskSpace else {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useGB, .useMB]
            formatter.countStyle = .file
            let required = formatter.string(fromByteCount: minimumRequiredDiskBytes)
            errorMessage = "At least \(required) of free disk space is required for this quality."
            return
        }

        if mode == .streaming {
            if !permissions.cameraGranted {
                await permissions.request(.camera)
            }
            guard permissions.cameraGranted else {
                errorMessage = "Camera permission is required for Stream + Cam mode."
                return
            }
            guard selectedCamera != nil else {
                errorMessage = "Select an available camera."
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

        recordingState = .starting
        await preflightMicMonitor.stopAndWait()
        microphoneLevel = .silent
        systemAudioLevel = .silent
        microphoneMonitorStartedAt = Date()
        systemMonitorStartedAt = capturesSystemAudio ? Date() : nil
        lastMicrophoneSampleAt = nil
        lastSystemSampleAt = nil
        lastMicrophoneSignalAt = nil
        lastSystemSignalAt = nil
        microphoneSignalDetectedSinceStart = false
        mixedAudioClippingUntil = nil
        mixedAudioIsClipping = false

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

    func stopRecording() async {
        recordingState = .stopping
        statusMessage = "Finalizing…"
        let url = await recorder.stop()
        stopTimer()
        recordingState = .idle
        systemAudioLevel = .silent
        systemAudioHealth = .inactive
        mixedAudioClippingUntil = nil
        mixedAudioIsClipping = false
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
        recordStartedAt = Date()
        elapsed = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordStartedAt else { return }
                self.elapsed = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        recordStartedAt = nil
    }

    private func restartPreflightMicMonitoring() {
        guard !recordingState.isActive else { return }
        guard permissions.microphoneGranted, selectedMic != nil else {
            microphoneLevel = .silent
            microphoneHealth = .unavailable
            preflightMicMonitor.requestStop()
            return
        }

        preflightMicError = nil
        microphoneLevel = .silent
        microphoneHealth = .listening
        microphoneMonitorStartedAt = Date()
        lastMicrophoneSampleAt = nil
        lastMicrophoneSignalAt = nil
        microphoneSignalDetectedSinceStart = false
        microphoneClippingUntil = nil
        preflightMicMonitor.start(deviceID: selectedMicID)
    }

    private func receiveAudioLevel(_ source: AudioMeterSource, sample: AudioLevelSample) {
        let now = Date()
        switch source {
        case .preflightMicrophone:
            guard !recordingState.isActive else { return }
            updateMicrophoneLevel(sample, at: now)
        case .microphone:
            guard recordingState.isActive else { return }
            updateMicrophoneLevel(sample, at: now)
        case .system:
            let adjusted = sample.applying(gain: systemGain)
            systemAudioLevel = adjusted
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

    private func updateMicrophoneLevel(_ sample: AudioLevelSample, at now: Date) {
        let adjusted = sample.applying(gain: micGain)
        microphoneLevel = adjusted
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
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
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

    private func updateAudioHealth(at now: Date) {
        mixedAudioIsClipping = mixedAudioClippingUntil.map { $0 > now } ?? false
        if lastMicrophoneSampleAt.map({ now.timeIntervalSince($0) > 0.35 }) ?? false {
            microphoneLevel = .silent
        }
        if lastSystemSampleAt.map({ now.timeIntervalSince($0) > 0.35 }) ?? false {
            systemAudioLevel = .silent
        }

        if micGain <= 0.001 {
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
        } else if !recordingState.isActive, !microphoneSignalDetectedSinceStart {
            microphoneHealth = .silent
        } else {
            microphoneHealth = .healthy
        }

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
