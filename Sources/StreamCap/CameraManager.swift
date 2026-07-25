import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// Owns the AVCaptureSession, preview, and a locked latest frame for software compositing.
final class CameraManager: NSObject, ObservableObject {
    @MainActor @Published private(set) var devices: [CameraChoice] = []
    @MainActor @Published var selectedDeviceID: String?
    @MainActor @Published private(set) var isRunning = false
    @MainActor @Published var errorMessage: String?

    let session = AVCaptureSession()
    private var videoInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.streamcap.camera.session")
    private let frameQueue = DispatchQueue(label: "com.streamcap.camera.frames")

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?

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
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameLock.lock()
        latestPixelBuffer = pb
        frameLock.unlock()
    }
}
