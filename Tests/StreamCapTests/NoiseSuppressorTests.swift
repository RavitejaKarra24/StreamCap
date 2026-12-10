import XCTest
@testable import StreamCap

/// The three ways a spectral-subtraction stage breaks silently: wrong FFT scaling
/// (output uniformly too loud or too quiet), broken overlap-add (amplitude ripple at
/// the hop rate), and a noise floor that eats the signal along with the noise. None
/// of them throw — they just make recordings sound wrong — so each gets a check.
final class NoiseSuppressorTests: XCTestCase {
    private let sampleRate: Float = 48_000

    /// Deterministic noise, so a failure is reproducible rather than a coin flip.
    private struct Noise {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        mutating func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let bits = Float((state >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF)
            return (bits - 0.5) * 2
        }
    }

    private func rms(_ values: ArraySlice<Float>) -> Float {
        guard !values.isEmpty else { return 0 }
        return (values.reduce(Float(0)) { $0 + $1 * $1 } / Float(values.count)).squareRoot()
    }

    /// Feeds the input in irregular chunks, because real capture buffers are never a
    /// tidy multiple of the hop size and a framing bug only shows up when they are not.
    private func process(_ input: [Float]) throws -> [Float] {
        let suppressor = try XCTUnwrap(NoiseSuppressor())
        var output: [Float] = []
        var offset = 0
        let chunkSizes = [512, 300, 1024, 177, 800]
        var index = 0
        while offset < input.count {
            let size = min(chunkSizes[index % chunkSizes.count], input.count - offset)
            index += 1
            input.withUnsafeBufferPointer { buffer in
                output.append(contentsOf: suppressor.process(buffer.baseAddress! + offset, count: size))
            }
            offset += size
        }
        return output
    }

    private func sine(_ count: Int, frequency: Float, amplitude: Float = 0.5) -> [Float] {
        (0..<count).map { amplitude * sin(2 * .pi * frequency * Float($0) / sampleRate) }
    }

    func testReconstructionIsSampleAccurateDuringWarmup() throws {
        // The first 40 frames pass through untouched by design, which isolates the FFT
        // round trip, the windowing, and the overlap-add normalisation from the gain
        // curve. Any scaling error shows up here as a non-zero difference.
        let tone = sine(9_000, frequency: 440)
        let output = try process(tone)

        // Steady state begins once four Hann windows overlap: fftSize - hop = 768.
        let start = 768
        let end = min(output.count, tone.count) - 8
        XCTAssertGreaterThan(end, start, "not enough output to compare")

        var worst: Float = 0
        for index in start..<end {
            worst = max(worst, abs(output[index] - tone[index]))
        }
        XCTAssertLessThan(worst, 0.002, "round trip is not unity gain (max error \(worst))")
    }

    func testNoHopRateAmplitudeRipple() throws {
        // A broken COLA normalisation can average out to the right level while
        // rippling at the hop rate. Compare each block against the same block of
        // input — 256 samples is not a whole number of 440 Hz periods, so comparing
        // blocks to each other would measure the input's own variation instead.
        let tone = sine(9_000, frequency: 440)
        let output = try process(tone)

        var worstDeviation: Float = 0
        var index = 768
        while index + 256 < min(output.count, tone.count) - 8 {
            let outputLevel = rms(output[index..<(index + 256)])
            let inputLevel = rms(tone[index..<(index + 256)])
            worstDeviation = max(worstDeviation, abs(outputLevel / max(inputLevel, 1e-9) - 1))
            index += 256
        }
        XCTAssertLessThan(worstDeviation, 0.01, "amplitude ripples at the hop rate")
    }

    func testSteadyNoiseIsAttenuated() throws {
        var generator = Noise()
        let input = (0..<96_000).map { _ in generator.next() * 0.05 }
        let output = try process(input)
        XCTAssertGreaterThan(output.count, 90_000)

        // Measure well past the warmup and the pass-through window.
        let inputLevel = rms(input[60_000..<90_000])
        let outputLevel = rms(output[60_000..<90_000])
        let reductionDB = 20 * log10(max(outputLevel, 1e-9) / max(inputLevel, 1e-9))
        XCTAssertLessThan(reductionDB, -10, "only \(reductionDB) dB of reduction")
    }

    func testSignalSurvivesSuppression() throws {
        // Half a second of room tone to learn from, then a tone on top of it. Removing
        // the noise must not take the voice with it.
        var generator = Noise()
        let input = (0..<96_000).map { index -> Float in
            let noise = generator.next() * 0.05
            let speech: Float = index > 24_000
                ? 0.4 * sin(2 * .pi * 300 * Float(index) / sampleRate)
                : 0
            return noise + speech
        }
        let output = try process(input)
        XCTAssertGreaterThan(output.count, 90_000)

        let retained = rms(output[60_000..<90_000]) / max(rms(input[60_000..<90_000]), 1e-9)
        XCTAssertGreaterThan(retained, 0.8, "suppression ate the signal (kept \(retained))")
    }

    func testOutputIsFiniteAndInRange() throws {
        // Clipping or NaN here would be written straight into the recording.
        var generator = Noise()
        let input = (0..<48_000).map { _ in generator.next() * 0.9 }
        let output = try process(input)
        for sample in output {
            XCTAssertTrue(sample.isFinite, "non-finite sample in output")
            XCTAssertLessThanOrEqual(abs(sample), 1.5)
        }
    }

    func testResetClearsTheLearnedNoiseFloor() throws {
        let suppressor = try XCTUnwrap(NoiseSuppressor())
        var generator = Noise()
        let noise = (0..<48_000).map { _ in generator.next() * 0.05 }
        noise.withUnsafeBufferPointer { buffer in
            _ = suppressor.process(buffer.baseAddress!, count: noise.count)
        }

        suppressor.reset()

        // After a reset the warmup starts over, so this pass is unity gain again —
        // which is what stops one room's noise floor leaking into the next recording.
        let tone = sine(4_096, frequency: 440)
        var output: [Float] = []
        tone.withUnsafeBufferPointer { buffer in
            output = suppressor.process(buffer.baseAddress!, count: tone.count)
        }
        XCTAssertGreaterThanOrEqual(output.count, tone.count - 768)

        var worst: Float = 0
        for index in 768..<min(output.count, tone.count) {
            worst = max(worst, abs(output[index] - tone[index]))
        }
        XCTAssertLessThan(worst, 0.002, "reset did not restore pass-through behaviour")
    }

    func testEmptyInputIsHandled() throws {
        let suppressor = try XCTUnwrap(NoiseSuppressor())
        let empty: [Float] = [0]
        let output = empty.withUnsafeBufferPointer { buffer in
            suppressor.process(buffer.baseAddress!, count: 0)
        }
        XCTAssertTrue(output.isEmpty)
    }

    func testSilentStartupDoesNotLockOutNoiseSuppression() throws {
        // Half a second of digital zeros (muted mic / Bluetooth init) followed by room
        // noise must still learn the noise floor once non-silent audio begins.
        var generator = Noise()
        let silence = [Float](repeating: 0, count: 24_000)
        let roomNoise = (0..<96_000).map { _ in generator.next() * 0.05 }
        let input = silence + roomNoise
        let output = try process(input)
        XCTAssertGreaterThan(output.count, 110_000)

        let inputLevel = rms(input[84_000..<110_000])
        let outputLevel = rms(output[84_000..<110_000])
        let reductionDB = 20 * log10(max(outputLevel, 1e-9) / max(inputLevel, 1e-9))
        XCTAssertLessThan(reductionDB, -10, "silent startup locked out suppression (\(reductionDB) dB)")
    }
}
