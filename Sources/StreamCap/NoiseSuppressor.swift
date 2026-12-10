import Accelerate
import Foundation

/// Spectral-subtraction noise reduction for the 48 kHz mono microphone stream.
///
/// **Why this rather than `AUVoiceProcessingIO`,** which macOS ships for free: that is
/// an *I/O* audio unit, so it has to own the input device. `MicCapture` deliberately
/// opens the chosen device through `AVCaptureSession` instead, because
/// `AVCaptureDevice.uniqueID` frequently does not match Core Audio's UID for Bluetooth
/// headsets — the default-input switch silently fails and the built-in mic keeps
/// recording (see the note at the top of `MicCapture.swift`). Keeping that device
/// selection working means doing the noise reduction on the samples ourselves.
///
/// Removes *steady* broadband noise: fans, hiss, room tone, air conditioning. It does
/// not remove transients like keyboard clicks, which occupy the same spectrum as
/// speech and cannot be separated by a noise floor estimate.
///
/// Not thread-safe. `MicCapture` owns one instance and touches it only from its
/// sample queue.
final class NoiseSuppressor {
    private let fftSize = 1024
    private let hop = 256
    private let log2n: vDSP_Length = 10
    /// Packed real FFT gives `fftSize / 2` slots: slot 0 holds DC in `realp` and
    /// Nyquist in `imagp`, the rest are genuine complex bins.
    private let bins: Int

    private let fftSetup: FFTSetup
    private let realp: UnsafeMutablePointer<Float>
    private let imagp: UnsafeMutablePointer<Float>

    private var window: [Float]
    private var scratch: [Float]
    private var magnitude: [Float]
    private var gain: [Float]
    private var smoothedGain: [Float]
    private var noiseMagnitude: [Float]

    /// Samples waiting to be framed, and finished samples waiting to be handed back.
    private var input: [Float] = []
    private var output: [Float] = []
    /// Overlap-add tail carried between frames.
    private var overlap: [Float]

    private var framesProcessed = 0

    // MARK: Tuning

    /// Frames spent learning the noise floor before any attenuation is applied.
    /// 40 hops at 48 kHz is roughly 210 ms — long enough to characterise room tone,
    /// short enough that it is over before anyone finishes saying "hello".
    private let warmupFrames = 40
    /// How aggressively the estimated noise floor is removed. Above ~2.5 this starts
    /// chewing into speech consonants.
    private let overSubtraction: Float = 1.8
    /// Never attenuate below this. Driving bins to true zero is what produces the
    /// warbling "musical noise" artefact; leaving a floor masks it.
    private let spectralFloor: Float = 0.06
    /// A frame is treated as noise-only (and folded into the estimate) when it is no
    /// louder than this multiple of the current floor.
    private let noiseUpdateThreshold: Float = 1.6
    /// Per-frame smoothing of the gain curve, which also suppresses musical noise.
    private let gainSmoothing: Float = 0.6

    init?() {
        bins = fftSize / 2
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        fftSetup = setup
        realp = UnsafeMutablePointer<Float>.allocate(capacity: bins)
        imagp = UnsafeMutablePointer<Float>.allocate(capacity: bins)
        realp.initialize(repeating: 0, count: bins)
        imagp.initialize(repeating: 0, count: bins)

        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))

        scratch = [Float](repeating: 0, count: fftSize)
        overlap = [Float](repeating: 0, count: fftSize)
        magnitude = [Float](repeating: 0, count: bins)
        gain = [Float](repeating: 1, count: bins)
        smoothedGain = [Float](repeating: 1, count: bins)
        noiseMagnitude = [Float](repeating: 0, count: bins)

        input.reserveCapacity(fftSize * 2)
        output.reserveCapacity(fftSize * 2)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        realp.deallocate()
        imagp.deallocate()
    }

    /// Clears every bit of carried state. Called between recordings so a previous
    /// room's noise floor never leaks into a new one.
    func reset() {
        input.removeAll(keepingCapacity: true)
        output.removeAll(keepingCapacity: true)
        for index in 0..<fftSize { overlap[index] = 0 }
        for index in 0..<bins {
            noiseMagnitude[index] = 0
            smoothedGain[index] = 1
        }
        framesProcessed = 0
    }

    /// Feeds `count` samples in and returns however many finished samples are ready.
    ///
    /// Output lags input by `fftSize - hop` samples (16 ms at 48 kHz) while the first
    /// frame fills. That is under one video frame even at 60 fps, and the ring buffer
    /// pads with silence in the meantime, so the delay is inaudible and self-correcting.
    func process(_ samples: UnsafePointer<Float>, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        input.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))

        while input.count >= fftSize {
            processOneFrame()
            input.removeFirst(hop)
        }

        guard !output.isEmpty else { return [] }
        let ready = output
        output.removeAll(keepingCapacity: true)
        return ready
    }

    // MARK: - Frame processing

    private func processOneFrame() {
        // Analysis window.
        for index in 0..<fftSize {
            scratch[index] = input[index] * window[index]
        }

        forwardFFT()

        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(bins))

        updateNoiseEstimate()
        computeGain()

        // Scaling both parts by the same real gain rescales the bin without touching
        // its phase, which is what keeps the reconstruction free of phase artefacts.
        vDSP_vmul(realp, 1, smoothedGain, 1, realp, 1, vDSP_Length(bins))
        vDSP_vmul(imagp, 1, smoothedGain, 1, imagp, 1, vDSP_Length(bins))

        inverseFFT()

        // Synthesis window + overlap-add. Hann analysis and synthesis at a hop of
        // fftSize / 4 sum to a constant 1.5, so dividing by that restores unity gain.
        let normalization: Float = 1.5
        for index in 0..<fftSize {
            overlap[index] += scratch[index] * window[index] / normalization
        }

        output.append(contentsOf: overlap[0..<hop])

        // Slide the accumulator down by one hop and clear the exposed tail.
        for index in 0..<(fftSize - hop) {
            overlap[index] = overlap[index + hop]
        }
        for index in (fftSize - hop)..<fftSize {
            overlap[index] = 0
        }
    }

    private func updateNoiseEstimate() {
        var frameLevel: Float = 0
        vDSP_sve(magnitude, 1, &frameLevel, vDSP_Length(bins))
        var noiseLevel: Float = 0
        vDSP_sve(noiseMagnitude, 1, &noiseLevel, vDSP_Length(bins))

        if framesProcessed < warmupFrames {
            // Skip digitally silent frames (e.g. muted mic or headset init) so the
            // warmup window never finishes with a zero noise floor that locks out
            // future updates permanently.
            guard frameLevel > 1e-6 else { return }
            // Learn fast while warming up; everything here is assumed to be room tone.
            let alpha: Float = 0.85
            for index in 0..<bins {
                noiseMagnitude[index] = alpha * noiseMagnitude[index] + (1 - alpha) * magnitude[index]
            }
            framesProcessed += 1
            return
        }

        // After warmup only quiet frames update the floor, so speech is never mistaken
        // for noise and subtracted from itself.
        guard frameLevel <= noiseUpdateThreshold * noiseLevel else { return }
        let alpha: Float = 0.98
        for index in 0..<bins {
            noiseMagnitude[index] = alpha * noiseMagnitude[index] + (1 - alpha) * magnitude[index]
        }
    }

    private func computeGain() {
        guard framesProcessed >= warmupFrames else {
            // Pass through untouched until the floor is characterised.
            for index in 0..<bins { smoothedGain[index] = 1 }
            return
        }

        let epsilon: Float = 1e-9
        for index in 0..<bins {
            let magnitudeValue = magnitude[index]
            let estimate = overSubtraction * noiseMagnitude[index]
            let raw = 1 - estimate / max(magnitudeValue, epsilon)
            gain[index] = min(1, max(spectralFloor, raw))
        }
        // Slot 0 packs DC and Nyquist together. Neither carries speech, and DC offset
        // is worth removing outright, so pin it to the floor rather than reasoning
        // about a magnitude that mixes two unrelated bins.
        gain[0] = spectralFloor

        for index in 0..<bins {
            smoothedGain[index] = gainSmoothing * smoothedGain[index]
                + (1 - gainSmoothing) * gain[index]
        }
    }

    // MARK: - FFT

    private func forwardFFT() {
        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        scratch.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) { complex in
                vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(bins))
            }
        }
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    private func inverseFFT() {
        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        scratch.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) { complex in
                vDSP_ztoc(&split, 1, complex, 2, vDSP_Length(bins))
            }
        }
        // `vDSP_fft_zrip` scales the forward pass by 2 and leaves the inverse unscaled,
        // so a round trip comes back 2N times too loud.
        var scale = 1 / Float(2 * fftSize)
        scratch.withUnsafeMutableBufferPointer { buffer in
            vDSP_vsmul(buffer.baseAddress!, 1, &scale, buffer.baseAddress!, 1, vDSP_Length(fftSize))
        }
    }
}
