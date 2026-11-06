import Foundation

/// Thread-safe float PCM ring buffer that bridges the microphone capture thread to the
/// recorder's audio queue, where system audio and microphone are mixed.
final class PCMRingBuffer: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var readIndex = 0
    private var available = 0
    private let lock = NSLock()

    init(capacity: Int) {
        self.capacity = max(capacity, 2048)
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        storage.deallocate()
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        readIndex = 0
        available = 0
    }

    /// Appends `count` samples. When full, the oldest samples are overwritten: stale
    /// audio is worth less than the newest.
    func write(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        // Only the newest `capacity` samples can survive a write this large.
        let kept = min(count, capacity)
        let source = samples + (count - kept)
        let writeIndex = (readIndex + available) % capacity
        copyIn(source, count: kept, at: writeIndex)

        let overflow = max(0, available + kept - capacity)
        readIndex = (readIndex + overflow) % capacity
        available = min(available + kept, capacity)
    }

    /// Reads up to `count` samples. Missing samples are filled with zeros.
    /// Returns the number of real (non-padded) samples consumed.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        let real = min(count, available)
        let first = min(real, capacity - readIndex)
        destination.update(from: storage + readIndex, count: first)
        (destination + first).update(from: storage, count: real - first)
        (destination + real).update(repeating: 0, count: count - real)

        readIndex = (readIndex + real) % capacity
        available -= real
        return real
    }

    /// Must hold `lock`. `count` is at most `capacity`.
    private func copyIn(_ source: UnsafePointer<Float>, count: Int, at index: Int) {
        let first = min(count, capacity - index)
        (storage + index).update(from: source, count: first)
        storage.update(from: source + first, count: count - first)
    }
}
