import Foundation

/// Runs a lightweight microphone capture while idle so users can verify their
/// selected input before starting a recording. Work is serialized because
/// starting some Bluetooth inputs can block briefly while the route changes.
final class PreflightMicMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.streamcap.preflight-mic")
    private let capture = MicCapture(ring: PCMRingBuffer(capacity: 48_000))
    private let generationLock = NSLock()
    private var generation = 0

    init(
        onLevel: @escaping @Sendable (AudioLevelSample) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        capture.onLevel = onLevel
        self.onError = onError
    }

    private let onError: @Sendable (Error) -> Void

    func start(deviceID: String?) {
        let token = nextGeneration()
        queue.async { [capture, onError] in
            guard self.isCurrent(token) else { return }
            capture.stop()
            guard self.isCurrent(token) else { return }
            do {
                try capture.start(deviceID: deviceID, restoreDefaultInputAfterStart: true)
            } catch {
                guard self.isCurrent(token) else { return }
                onError(error)
            }
        }
    }

    func requestStop() {
        _ = nextGeneration()
        queue.async { [capture] in
            capture.stop()
        }
    }

    func stopAndWait() async {
        _ = nextGeneration()
        await withCheckedContinuation { continuation in
            queue.async { [capture] in
                capture.stop()
                continuation.resume()
            }
        }
    }

    private func nextGeneration() -> Int {
        generationLock.lock()
        generation += 1
        let value = generation
        generationLock.unlock()
        return value
    }

    private func isCurrent(_ value: Int) -> Bool {
        generationLock.lock()
        let matches = generation == value
        generationLock.unlock()
        return matches
    }
}
