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

    private var timer: Timer?
    private var recordStartedAt: Date?
    private var cancellables = Set<AnyCancellable>()

    var selectedDisplay: DisplayChoice? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first
    }

    var canRecord: Bool {
        permissions.screenGranted
            && permissions.microphoneGranted
            && selectedDisplay != nil
            && !recordingState.isActive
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
                }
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
    }

    func bootstrap() async {
        await permissions.refresh()
        // Request camera up-front in stream mode so the tile can appear immediately.
        if mode == .streaming, !permissions.cameraGranted {
            await permissions.request(.camera)
        }
        await refreshDevices()
        handleModeChange(mode)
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

        guard permissions.screenGranted else {
            errorMessage = "Screen & System Audio permission is required."
            return
        }
        guard let display = selectedDisplay else {
            errorMessage = "Select a display to capture."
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
        }
    }

    func stopRecording() async {
        recordingState = .stopping
        statusMessage = "Finalizing…"
        let url = await recorder.stop()
        stopTimer()
        recordingState = .idle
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
}
