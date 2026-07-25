import Foundation

/// Simple thread-safe float PCM ring buffer used to bridge mic taps into the
/// ScreenCaptureKit audio callback where system + mic are mixed.
final class PCMRingBuffer: @unchecked Sendable {
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var available = 0
    private let lock = NSLock()

    init(capacity: Int) {
        storage = Array(repeating: 0, count: max(capacity, 2048))
    }

    var capacity: Int { storage.count }

    var availableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        readIndex = 0
        writeIndex = 0
        available = 0
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        for i in 0..<count {
            storage[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % storage.count
            if available < storage.count {
                available += 1
            } else {
                // Overwrite oldest sample.
                readIndex = (readIndex + 1) % storage.count
            }
        }
    }

    /// Reads up to `count` samples. Missing samples are filled with zeros.
    /// Returns the number of real (non-padded) samples consumed.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        var real = 0
        for i in 0..<count {
            if available > 0 {
                destination[i] = storage[readIndex]
                readIndex = (readIndex + 1) % storage.count
                available -= 1
                real += 1
            } else {
                destination[i] = 0
            }
        }
        return real
    }

    /// Drops samples without reading (used to discard pre-roll after warmup).
    func discard(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let n = min(count, available)
        readIndex = (readIndex + n) % storage.count
        available -= n
    }
}
