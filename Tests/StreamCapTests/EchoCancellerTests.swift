import XCTest
@testable import StreamCap

/// An echo canceller has two ways to fail and only one of them is obvious. It can
/// leave the echo in — the bug it exists for — or it can take the narrator out with
/// it, which is worse, because the recording sounds broken rather than sloppy. The
/// cases below cover both directions, plus the two situations where it must do nothing
/// at all: no playback, and playback the microphone cannot hear (headphones).
final class EchoCancellerTests: XCTestCase {
    private let sampleRate: Float = 48_000

    /// Deterministic noise, so a failure is reproducible rather than a coin flip.
    private struct Noise {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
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

    private func sine(_ count: Int, frequency: Float, amplitude: Float = 0.5) -> [Float] {
        (0..<count).map { amplitude * sin(2 * .pi * frequency * Float($0) / sampleRate) }
    }

    private func noise(_ count: Int, amplitude: Float) -> [Float] {
        var generator = Noise()
        return (0..<count).map { _ in generator.next() * amplitude }
    }

    /// What the speakers do to the reference on the way back into the microphone: a
    /// bulk delay plus a couple of reflections. 40 ms sits inside the ~170 ms the
    /// partitioned fit spans, and lands between two hops, so it also checks that a
    /// delay which is not a whole number of frames still gets found.
    private func echo(of reference: [Float], delay: Int = 1_920, gain: Float = 0.35) -> [Float] {
        let taps: [(offset: Int, gain: Float)] = [(0, gain), (37, gain * 0.4), (91, gain * 0.2)]
        var result = [Float](repeating: 0, count: reference.count)
        for index in 0..<reference.count {
            var sum: Float = 0
            for tap in taps {
                let source = index - delay - tap.offset
                if source >= 0 { sum += reference[source] * tap.gain }
            }
            result[index] = sum
        }
        return result
    }

    /// Feeds both streams in irregular chunks, because real capture buffers are never a
    /// tidy multiple of the hop size and a framing bug only shows up when they are not.
    /// The reference for a block goes in before the microphone block itself, which is
    /// the order `ScreenRecorder` uses.
    private func run(mic: [Float], reference: [Float]) throws -> [Float] {
        let canceller = try XCTUnwrap(EchoCanceller())
        var output = mic
        var offset = 0
        let chunkSizes = [512, 300, 1_024, 177, 800]
        var index = 0
        while offset < output.count {
            let size = min(chunkSizes[index % chunkSizes.count], output.count - offset)
            index += 1
            reference.withUnsafeBufferPointer { buffer in
                canceller.pushReference(buffer.baseAddress! + offset, count: size)
            }
            output.withUnsafeMutableBufferPointer { buffer in
                canceller.process(mic: buffer.baseAddress! + offset, count: size)
            }
            offset += size
        }
        return output
    }

    /// Everything is measured well past the ~0.3 s the fit spends learning.
    private var steadyState: Range<Int> { 60_000..<140_000 }

    func testSpeakerEchoIsRemovedFromTheMicrophone() throws {
        // The reported bug: a video plays through the speakers and the microphone
        // records it too. Nothing else is in the room.
        let reference = noise(144_000, amplitude: 0.5)
        let mic = echo(of: reference)
        let output = try run(mic: mic, reference: reference)

        let before = rms(mic[steadyState])
        let after = rms(output[steadyState])
        let reductionDB = 20 * log10(max(after, 1e-9) / max(before, 1e-9))
        XCTAssertLessThan(reductionDB, -20, "only \(reductionDB) dB of echo removed")
    }

    func testNarrationSurvivesTalkingOverThePlayback() throws {
        // Double talk: the video is already playing when the user starts narrating over
        // it, which is the order it happens in — playback first, then someone decides to
        // talk. The echo should go and the voice should stay, so the output should land
        // near the voice on its own rather than near the microphone signal.
        //
        // Adaptation is frozen for the whole voiced stretch by the double-talk test, so
        // this is also the check that a frozen filter keeps cancelling rather than
        // drifting off the echo it had already found.
        let reference = noise(240_000, amplitude: 0.5)
        let voice = (0..<240_000).map { index -> Float in
            index < 96_000 ? 0 : 0.4 * sin(2 * .pi * 300 * Float(index) / sampleRate)
        }
        let echoed = echo(of: reference)
        let mic = zip(voice, echoed).map(+)
        let output = try run(mic: mic, reference: reference)

        let voiced = 140_000..<230_000
        let retained = rms(output[voiced]) / max(rms(voice[voiced]), 1e-9)
        XCTAssertGreaterThan(retained, 0.6, "the narrator was suppressed along with the echo")
        XCTAssertLessThan(retained, 1.4, "the echo is still riding on top of the narration")
    }

    func testHeadphonesLeaveTheMicrophoneAlone() throws {
        // Same playback, but on headphones: the microphone never hears it, so there is
        // no coupling to find and the voice must come through untouched. Fitting one
        // anyway is the failure mode that would make every headphone recording sound
        // like it was being ducked.
        let reference = noise(144_000, amplitude: 0.5)
        let voice = sine(144_000, frequency: 300, amplitude: 0.4)
        let output = try run(mic: voice, reference: reference)

        let retained = rms(output[steadyState]) / max(rms(voice[steadyState]), 1e-9)
        XCTAssertGreaterThan(retained, 0.9, "suppressed a voice that had no echo in it (kept \(retained))")
    }

    func testSilentPlaybackIsUnityGain() throws {
        // Nothing playing: the canceller is still in the signal path, so its FFT round
        // trip, windowing and overlap-add have to be transparent. A scaling error here
        // would quietly change the level of every recording.
        let voice = sine(144_000, frequency: 440, amplitude: 0.5)
        let output = try run(mic: voice, reference: [Float](repeating: 0, count: voice.count))

        let retained = rms(output[steadyState]) / max(rms(voice[steadyState]), 1e-9)
        XCTAssertEqual(retained, 1, accuracy: 0.01, "round trip is not unity gain")
    }

    func testOutputBufferIsFilledBeforeAnalysisHasStarted() throws {
        // The caller mixes these samples against a system-audio block of the same length,
        // so a short write would desynchronise the whole audio track — and the one place
        // that could happen is the initial fill, before a full window has arrived and
        // there is anything to hand back. Every slot must come out silent rather than
        // still holding what the caller passed in.
        let canceller = try XCTUnwrap(EchoCanceller())
        var chunk = sine(480, frequency: 440, amplitude: 0.5)
        chunk.withUnsafeMutableBufferPointer { buffer in
            canceller.process(mic: buffer.baseAddress!, count: 480)
        }
        XCTAssertEqual(chunk, [Float](repeating: 0, count: 480), "process left part of the buffer unwritten")
    }

    func testProcessDoesNotWritePastTheRequestedCount() throws {
        // `count` is the caller's frame count, not the buffer's length: in the mic-only
        // path it is a fixed 480 out of a buffer sized by something else entirely.
        let canceller = try XCTUnwrap(EchoCanceller())
        let reference = noise(48_000, amplitude: 0.4)
        var buffer = sine(48_000, frequency: 300, amplitude: 0.4)
        let guardValue: Float = -12.5
        var offset = 0
        while offset + 480 <= 47_520 {
            buffer[offset + 480] = guardValue
            reference.withUnsafeBufferPointer { source in
                canceller.pushReference(source.baseAddress! + offset, count: 480)
            }
            buffer.withUnsafeMutableBufferPointer { target in
                canceller.process(mic: target.baseAddress! + offset, count: 480)
            }
            XCTAssertEqual(buffer[offset + 480], guardValue, "process wrote past count")
            offset += 480
        }
    }

    func testOutputIsFiniteAndInRange() throws {
        // Clipping or NaN here would be written straight into the recording. Loud
        // playback, and a coupling far stronger than any real room, so the filter is
        // working near the top of its range.
        let reference = noise(96_000, amplitude: 0.9)
        let mic = echo(of: reference, gain: 0.5)
        let output = try run(mic: mic, reference: reference)
        for sample in output {
            XCTAssertTrue(sample.isFinite, "non-finite sample in output")
            XCTAssertLessThanOrEqual(abs(sample), 1.5)
        }
    }

    func testResetClearsTheLearnedEchoPath() throws {
        // A fit made in one recording must not attenuate the next one, where the volume,
        // the route, or the room may all be different.
        let canceller = try XCTUnwrap(EchoCanceller())
        let reference = noise(96_000, amplitude: 0.5)
        var echoed = echo(of: reference)
        reference.withUnsafeBufferPointer { buffer in
            canceller.pushReference(buffer.baseAddress!, count: reference.count)
        }
        let echoedCount = echoed.count
        echoed.withUnsafeMutableBufferPointer { buffer in
            canceller.process(mic: buffer.baseAddress!, count: echoedCount)
        }

        canceller.reset()

        // With no reference at all after the reset, this pass is unity gain again.
        var voice = sine(96_000, frequency: 440, amplitude: 0.5)
        let original = voice
        voice.withUnsafeMutableBufferPointer { buffer in
            canceller.process(mic: buffer.baseAddress!, count: original.count)
        }
        let retained = rms(voice[48_000..<90_000]) / max(rms(original[48_000..<90_000]), 1e-9)
        XCTAssertEqual(retained, 1, accuracy: 0.01, "reset did not restore pass-through behaviour")
    }

    func testEmptyInputIsHandled() throws {
        let canceller = try XCTUnwrap(EchoCanceller())
        var empty: [Float] = [0]
        empty.withUnsafeMutableBufferPointer { buffer in
            canceller.pushReference(buffer.baseAddress!, count: 0)
            canceller.process(mic: buffer.baseAddress!, count: 0)
        }
        XCTAssertEqual(empty, [0])
    }

    func testNoMidStreamZeroDropoutsOnMicOnlyChunkSize() throws {
        // The mic-only path feeds 480-sample chunks; once the initial 1024-sample
        // analysis latency has elapsed, a continuous tone must never contain a burst
        // of spliced zero samples.
        let canceller = try XCTUnwrap(EchoCanceller())
        var output = sine(48_000, frequency: 440, amplitude: 0.5)
        var offset = 0
        while offset + 480 <= output.count {
            output.withUnsafeMutableBufferPointer { buffer in
                canceller.process(mic: buffer.baseAddress! + offset, count: 480)
            }
            offset += 480
        }

        // Past startup + COLA settle (2048 samples), a 440 Hz sine crosses zero only
        // for isolated samples, never for 8 consecutive samples.
        var consecutiveSilent = 0
        for index in 2_048..<output.count {
            if abs(output[index]) < 1e-6 {
                consecutiveSilent += 1
                XCTAssertLessThan(consecutiveSilent, 8, "zero dropout at sample \(index)")
            } else {
                consecutiveSilent = 0
            }
        }
    }

    func testStartupReferenceBacklogStillCancelsEcho() throws {
        // Simulates reference audio arriving before the mic timer begins pulling chunks;
        // stale backlog must be discarded rather than permanently lagging partition 0.
        let canceller = try XCTUnwrap(EchoCanceller())
        let reference = noise(144_000, amplitude: 0.5)
        let mic = echo(of: reference, delay: 1_200, gain: 0.35)
        var output = mic

        let backlog = 3_500
        reference.withUnsafeBufferPointer { buffer in
            canceller.pushReference(buffer.baseAddress!, count: backlog)
        }

        var offset = 0
        while offset < output.count {
            let size = min(480, output.count - offset)
            if offset + backlog < reference.count {
                let refSize = min(size, reference.count - (offset + backlog))
                reference.withUnsafeBufferPointer { buffer in
                    canceller.pushReference(buffer.baseAddress! + offset + backlog, count: refSize)
                }
            }
            output.withUnsafeMutableBufferPointer { buffer in
                canceller.process(mic: buffer.baseAddress! + offset, count: size)
            }
            offset += size
        }

        let before = rms(mic[steadyState])
        let after = rms(output[steadyState])
        let reductionDB = 20 * log10(max(after, 1e-9) / max(before, 1e-9))
        XCTAssertLessThan(reductionDB, -15, "only \(reductionDB) dB removed after startup backlog")
    }
}
