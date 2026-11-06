import CoreMedia
import XCTest
@testable import StreamCap

/// The recorder's per-callback audio pieces: the mix, the sample buffers it writes,
/// level metering, and the ring buffer that carries the microphone across threads.
final class AudioPathTests: XCTestCase {
    // MARK: Mix

    func testMixAppliesGainsAndPutsTheMicOnBothChannels() {
        let system: [Float] = [0.2, -0.4, 0.1, 0.3]
        let mic: [Float] = [0.5, -0.25]
        var out = [Float](repeating: .nan, count: 4)

        let clipped = AudioMix.mix(
            system: system, systemGain: 0.5,
            mic: mic, micGain: 0.4,
            frameCount: 2, into: &out
        )

        XCTAssertFalse(clipped)
        let expected: [Float] = [0.1 + 0.2, -0.2 + 0.2, 0.05 - 0.1, 0.15 - 0.1]
        for (value, want) in zip(out, expected) {
            XCTAssertEqual(value, want, accuracy: 1e-6)
        }
    }

    func testMixWithoutSystemAudioIsMicOnly() {
        let mic: [Float] = [0.3, -0.6]
        var out = [Float](repeating: .nan, count: 4)

        AudioMix.mix(system: nil, systemGain: 1, mic: mic, micGain: 1, frameCount: 2, into: &out)

        XCTAssertEqual(out, [0.3, 0.3, -0.6, -0.6])
    }

    func testMixClampsAndReportsClipping() {
        let system: [Float] = [0.9, -0.9]
        let mic: [Float] = [0.5]
        var out = [Float](repeating: 0, count: 2)

        let clipped = AudioMix.mix(
            system: system, systemGain: 1,
            mic: mic, micGain: 1,
            frameCount: 1, into: &out
        )

        XCTAssertTrue(clipped)
        XCTAssertEqual(out[0], 1)
        XCTAssertEqual(out[1], -0.4, accuracy: 1e-6)
    }

    // MARK: Sample buffers

    func testSampleBufferCarriesTheFilledSamplesFormatAndTime() throws {
        let time = CMTime(value: 4_800, timescale: 48_000)
        let buffer = try XCTUnwrap(AudioMix.makeSampleBuffer(frameCount: 3, presentationTime: time) { pointer in
            for index in 0..<6 { pointer[index] = Float(index) / 10 }
        })

        XCTAssertEqual(CMSampleBufferGetNumSamples(buffer), 3)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(buffer), time)
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(buffer))
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        XCTAssertEqual(asbd.mSampleRate, 48_000)
        XCTAssertEqual(asbd.mChannelsPerFrame, 2)

        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
        var samples = [Float](repeating: 0, count: 6)
        let status = samples.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(samples, [0, 0.1, 0.2, 0.3, 0.4, 0.5])
    }

    func testEmptySampleBufferIsRefused() {
        XCTAssertNil(AudioMix.makeSampleBuffer(frameCount: 0, presentationTime: .zero) { _ in })
    }

    // MARK: Metering

    func testLevelMeasuresRMSAndPeak() {
        let samples: [Float] = [0.5, -0.5, 0.5, -1]
        let level = AudioLevelSample.measure(samples, count: samples.count)
        XCTAssertEqual(level.peak, 1, accuracy: 1e-6)
        XCTAssertEqual(level.rms, (1.75 / 4 as Float).squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(AudioLevelSample.measure(samples, count: 0), .silent)
    }

    // MARK: Ring buffer

    func testRingReadsBackInOrderAndPadsAnUnderflowWithSilence() {
        let ring = PCMRingBuffer(capacity: 2_048)
        ring.write([1, 2, 3], count: 3)

        var out = [Float](repeating: .nan, count: 5)
        XCTAssertEqual(ring.read(into: &out, count: 5), 3)
        XCTAssertEqual(out, [1, 2, 3, 0, 0])
        XCTAssertEqual(ring.read(into: &out, count: 2), 0)
    }

    func testRingSurvivesWrappingPastTheEndOfStorage() {
        let ring = PCMRingBuffer(capacity: 2_048)
        var scratch = [Float](repeating: 0, count: 2_000)
        let first = (0..<2_000).map(Float.init)
        ring.write(first, count: first.count)
        ring.read(into: &scratch, count: 1_900)

        // 100 left near the end of storage; this write straddles the wrap.
        let second = (0..<500).map { Float(10_000 + $0) }
        ring.write(second, count: second.count)

        var out = [Float](repeating: 0, count: 600)
        XCTAssertEqual(ring.read(into: &out, count: 600), 600)
        XCTAssertEqual(Array(out[0..<100]), Array(first[1_900...]))
        XCTAssertEqual(Array(out[100...]), second)
    }

    func testRingOverflowKeepsTheNewestSamples() {
        let ring = PCMRingBuffer(capacity: 2_048)
        let samples = (0..<3_000).map(Float.init)
        ring.write(samples, count: 1_000)
        ring.write(Array(samples[1_000...]), count: 2_000)

        var out = [Float](repeating: 0, count: 2_048)
        XCTAssertEqual(ring.read(into: &out, count: 2_048), 2_048)
        XCTAssertEqual(out, Array(samples[(3_000 - 2_048)...]))
    }

    func testRingWriteLargerThanCapacityKeepsItsTail() {
        let ring = PCMRingBuffer(capacity: 2_048)
        let samples = (0..<5_000).map(Float.init)
        ring.write(samples, count: samples.count)

        var out = [Float](repeating: 0, count: 2_048)
        XCTAssertEqual(ring.read(into: &out, count: 2_048), 2_048)
        XCTAssertEqual(out, Array(samples[(5_000 - 2_048)...]))
    }

    func testRingResetDiscardsEverything() {
        let ring = PCMRingBuffer(capacity: 2_048)
        ring.write([1, 2, 3], count: 3)
        ring.reset()
        var out = [Float](repeating: .nan, count: 2)
        XCTAssertEqual(ring.read(into: &out, count: 2), 0)
        XCTAssertEqual(out, [0, 0])
    }
}
