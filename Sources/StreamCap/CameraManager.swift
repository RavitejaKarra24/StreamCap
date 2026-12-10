import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Owns the AVCaptureSession, preview, and a locked latest frame for software compositing.
///
/// `@unchecked Sendable` is accurate rather than a shortcut: published state is
/// `@MainActor`, every mutation of `session` / `videoInput` / `activeDeviceID` happens on
/// `sessionQueue`, and `latestPixelBuffer` is guarded by `frameLock` because the
/// recorder's video queue reads it.
final class CameraManager: NSObject, ObservableObject, @unchecked Sendable {
    @MainActor @Published private(set) var devices: [CameraChoice] = []
    @MainActor @Published var selectedDeviceID: String?
    @MainActor @Published private(set) var isRunning = false
    @MainActor @Published var errorMessage: String?
    /// width / height of the active camera stream (defaults to 16:9 until first frame).
    @MainActor @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0

    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.streamcap.camera.session")
    private let frameQueue = DispatchQueue(label: "com.streamcap.camera.frames")

    /// All three are confined to `sessionQueue`.
    private var videoInput: AVCaptureDeviceInput?
    private var isSessionRunning = false
    private var activeDeviceID: String?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    /// Last ratio seen off the main actor, so `aspectRatio` is only republished when
    /// it actually changes. Guarded by `frameLock`.
    private var lockedAspect: CGFloat = 16.0 / 9.0

    /// `preferred` is the camera the user chose, which may currently be unplugged —
    /// it wins whenever it is back, without the caller having to re-select it.
    @MainActor
    func refreshDevices(preferring preferred: String? = nil) {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        let mapped = discovery.devices.map { CameraChoice(id: $0.uniqueID, name: $0.localizedName) }
        devices = mapped
        if let preferred, mapped.contains(where: { $0.id == preferred }) {
            selectedDeviceID = preferred
        } else if selectedDeviceID == nil || !mapped.contains(where: { $0.id == selectedDeviceID }) {
            selectedDeviceID = mapped.first?.id
        }
        if selectedDeviceID != nil, errorMessage == "No camera available." {
            errorMessage = nil
        }
    }

    @MainActor
    func start() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        guard let selectedDeviceID else {
            errorMessage = "No camera available."
            return
        }
        configureAndRun(deviceID: selectedDeviceID, force: false)
    }

    /// Switches to whatever `selectedDeviceID` now holds.
    @MainActor
    func restartIfNeeded() {
        guard let selectedDeviceID else { return }
        configureAndRun(deviceID: selectedDeviceID, force: true)
    }

    /// Everything that touches the session runs here, serialized. `isRunning` on the
    /// main actor is a mirror of `isSessionRunning` and lags it, so it must never be
    /// used to decide whether work is needed — that check belongs on `sessionQueue`.
    private func configureAndRun(deviceID: String, force: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !force, self.isSessionRunning, self.activeDeviceID == deviceID { return }

            guard let device = AVCaptureDevice(uniqueID: deviceID) else {
                DispatchQueue.main.async { self.errorMessage = "Could not open the selected camera." }
                return
            }

            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.session.beginConfiguration()
            self.session.sessionPreset = .high

            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    self.videoInput = nil
                    self.isSessionRunning = false
                    self.activeDeviceID = nil
                    DispatchQueue.main.async {
                        self.errorMessage = "Camera input rejected."
                        self.isRunning = false
                    }
                    return
                }
                self.session.addInput(input)
                self.videoInput = input

                // Prefer a high landscape format close to 16:9 when available.
                Self.configurePreferredFormat(for: device)
                let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                if dims.width > 0, dims.height > 0 {
                    let ratio = CGFloat(dims.width) / CGFloat(dims.height)
                    self.frameLock.lock()
                    self.lockedAspect = ratio
                    self.frameLock.unlock()
                    DispatchQueue.main.async { self.aspectRatio = ratio }
                }

                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                self.videoOutput.setSampleBufferDelegate(self, queue: self.frameQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }

                // Keep upright orientation when possible.
                if let connection = self.videoOutput.connection(with: .video) {
                    if #available(macOS 14.0, *), connection.isVideoRotationAngleSupported(0) {
                        connection.videoRotationAngle = 0
                    }
                }

                self.session.commitConfiguration()
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                self.isSessionRunning = true
                self.activeDeviceID = deviceID
                DispatchQueue.main.async {
                    self.isRunning = true
                    self.errorMessage = nil
                }
            } catch {
                self.session.commitConfiguration()
                self.isSessionRunning = false
                self.activeDeviceID = nil
                DispatchQueue.main.async {
                    self.errorMessage = error.localizedDescription
                    self.isRunning = false
                }
            }
        }
    }

    @MainActor
    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.videoOutput.setSampleBufferDelegate(nil, queue: nil)
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.session.beginConfiguration()
            for input in self.session.inputs { self.session.removeInput(input) }
            for output in self.session.outputs { self.session.removeOutput(output) }
            self.session.commitConfiguration()
            self.videoInput = nil
            self.isSessionRunning = false
            self.activeDeviceID = nil
            self.frameLock.lock()
            self.latestPixelBuffer = nil
            self.frameLock.unlock()
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    /// Snapshot of the latest camera frame (caller should not retain long-term without copy).
    func latestFrame() -> CVPixelBuffer? {
        frameLock.lock()
        defer { frameLock.unlock() }
        return latestPixelBuffer
    }

    private static func configurePreferredFormat(for device: AVCaptureDevice) {
        // A 1280 px source is more than enough for a small PiP tile and avoids
        // spending camera/ISP bandwidth on detail that will be downscaled away.
        let candidates = device.formats.filter { format in
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return d.width >= d.height && d.width <= 1280
        }
        let best = candidates.max { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return da.width * da.height < db.width * db.height
        }
        guard let best else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = best
            // Assigning a frame duration outside `[minFrameDuration, maxFrameDuration]`
            // throws an uncaught ObjC `NSInvalidArgumentException` on cameras whose
            // minimum frame rate is above 24 fps (e.g. fixed 30/60 fps UVC webcams).
            let target = CMTime(value: 1, timescale: 24)
            let supports24fps = device.activeFormat.videoSupportedFrameRateRanges.contains { range in
                CMTimeCompare(range.minFrameDuration, target) <= 0
                    && CMTimeCompare(target, range.maxFrameDuration) <= 0
            }
            if supports24fps {
                // PiP motion remains natural at 24 fps while using less camera/ISP power.
                device.activeVideoMinFrameDuration = target
                device.activeVideoMaxFrameDuration = target
            }
        } catch {
            NSLog("StreamCap: camera format configure failed \(error.localizedDescription)")
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        frameLock.lock()
        latestPixelBuffer = pb
        if w > 0, h > 0 {
            let ratio = CGFloat(w) / CGFloat(h)
            let changed = abs(ratio - lockedAspect) > 0.01
            lockedAspect = ratio
            frameLock.unlock()
            if changed {
                DispatchQueue.main.async { self.aspectRatio = ratio }
            }
        } else {
            frameLock.unlock()
        }
    }
}
