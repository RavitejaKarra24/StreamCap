import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Owns the AVCaptureSession, preview, and a locked latest frame for software compositing.
final class CameraManager: NSObject, ObservableObject {
    @MainActor @Published private(set) var devices: [CameraChoice] = []
    @MainActor @Published var selectedDeviceID: String?
    @MainActor @Published private(set) var isRunning = false
    @MainActor @Published var errorMessage: String?
    /// width / height of the active camera stream (defaults to 16:9 until first frame).
    @MainActor @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0

    let session = AVCaptureSession()
    private var videoInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.streamcap.camera.session")
    private let frameQueue = DispatchQueue(label: "com.streamcap.camera.frames")

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var lockedAspect: CGFloat = 16.0 / 9.0

    /// Thread-safe aspect for overlay/compositor.
    nonisolated var currentAspectRatio: CGFloat {
        frameLock.lock(); defer { frameLock.unlock() }
        return lockedAspect
    }

    @MainActor
    func refreshDevices() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        let mapped = discovery.devices.map { CameraChoice(id: $0.uniqueID, name: $0.localizedName) }
        devices = mapped
        if selectedDeviceID == nil || !mapped.contains(where: { $0.id == selectedDeviceID }) {
            selectedDeviceID = mapped.first?.id
        }
    }

    @MainActor
    func start() {
        guard !isRunning else { return }
        guard let selectedDeviceID else {
            errorMessage = "No camera available."
            return
        }
        let deviceID = selectedDeviceID

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice(uniqueID: deviceID) else {
                DispatchQueue.main.async { self.errorMessage = "Could not open the selected camera." }
                return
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
                    DispatchQueue.main.async { self.errorMessage = "Camera input rejected." }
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
                DispatchQueue.main.async {
                    self.isRunning = true
                    self.errorMessage = nil
                }
            } catch {
                self.session.commitConfiguration()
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
            self.frameLock.lock()
            self.latestPixelBuffer = nil
            self.frameLock.unlock()
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    @MainActor
    func restartIfNeeded() {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.start()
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
            device.activeFormat = best
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 24 }) {
                // PiP motion remains natural at 24 fps while using less camera/ISP power.
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 24)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 24)
            }
            device.unlockForConfiguration()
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
