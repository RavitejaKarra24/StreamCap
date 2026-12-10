import Accelerate
import Foundation

/// Removes the Mac's own speaker output from the microphone signal.
///
/// **The bug this exists for.** With the built-in microphone and the built-in
/// speakers, anything playing on the machine — a video, a call, music — reaches the
/// microphone again a few tens of milliseconds later. When system audio is also being
/// recorded the result is an audible echo, because the same sound lands in the file
/// twice: once from the clean ScreenCaptureKit tap, and once as delayed speaker bleed
/// through the microphone. With system audio switched off it is still there, just as a
/// muddy duplicate of whatever was playing underneath the narration.
///
/// **Why this and not `AUVoiceProcessingIO`**, which ships with macOS and does exactly
/// this job: it is an *I/O* audio unit, so it has to own the input device. `MicCapture`
/// deliberately opens the chosen device through `AVCaptureSession` because
/// `AVCaptureDevice.uniqueID` frequently does not match Core Audio's UID for Bluetooth
/// headsets (see the note at the top of `MicCapture.swift`). Handing the device to a
/// voice-processing unit would bring back the "wrong microphone silently recorded" bug
/// that the capture-session design fixed.
///
/// **How it works.** Two stages, which is the conventional arrangement:
///
/// 1. A partitioned adaptive filter in the frequency domain estimates the echo from the
///    reference and subtracts it. Each bin carries one complex weight per partition, so
///    the delay never has to be measured — it falls out of which partitions end up
///    carrying weight. Crucially the fit is driven by the *correlation* between the two
///    signals, so microphone content the speakers cannot explain — the user's voice,
///    the room — pulls the weights toward zero rather than into itself. That is what
///    keeps this from turning into a machine for ducking the narrator, and it is why a
///    magnitude-only fit will not do: magnitudes are never negative, so a magnitude fit
///    happily attributes any loud microphone to the reference and suppresses it.
/// 2. A Wiener post-filter, because stage 1 cannot finish the job. Built-in laptop
///    speakers sit behind dynamics processing and distort audibly at normal listening
///    volume, and the ScreenCaptureKit tap is *upstream* of all of it, so part of the
///    echo is simply not a linear function of the reference. The post-filter attenuates
///    bins where what survived subtraction is small next to the echo that was estimated
///    for them — which is true of the nonlinear residue and false of real narration.
///
/// Not thread-safe. `ScreenRecorder` owns one instance and touches it only from its
/// audio queue, which is where both the ScreenCaptureKit audio callback and the
/// mic-only timer run.
final class EchoCanceller {
    private let fftSize = 1024
    private let hop = 256
    private let log2n: vDSP_Length = 10
    /// Packed real FFT gives `fftSize / 2` slots: slot 0 holds DC in `realp` and Nyquist
    /// in `imagp`, which is not a complex bin and is passed through untouched. Every
    /// vector operation below therefore runs over `bins - 1` values starting at index 1.
    private let bins: Int
    private let activeBins: Int
    /// How many past reference frames the filter spans. At a 256-sample hop this covers
    /// ~170 ms, comfortably containing the output latency, the flight time across the
    /// case, and the input latency of every built-in path.
    private let partitions = 32

    private let fftSetup: FFTSetup

    /// vDSP is used in place throughout, and Swift's exclusivity rules make that awkward
    /// for `[Float]`, so every buffer that is both read and written by one call is a raw
    /// allocation — the same choice the FFT split buffers have to make anyway.
    private let micReal: UnsafeMutablePointer<Float>
    private let micImag: UnsafeMutablePointer<Float>
    private let referenceReal: UnsafeMutablePointer<Float>
    private let referenceImag: UnsafeMutablePointer<Float>
    private let echoReal: UnsafeMutablePointer<Float>
    private let echoImag: UnsafeMutablePointer<Float>
    private let stepReal: UnsafeMutablePointer<Float>
    private let stepImag: UnsafeMutablePointer<Float>
    private let productReal: UnsafeMutablePointer<Float>
    private let productImag: UnsafeMutablePointer<Float>
    private let referencePower: UnsafeMutablePointer<Float>
    private let smoothedPower: UnsafeMutablePointer<Float>
    private let scratchBins: UnsafeMutablePointer<Float>
    private let echoMagnitude: UnsafeMutablePointer<Float>
    private let errorMagnitude: UnsafeMutablePointer<Float>
    private let gain: UnsafeMutablePointer<Float>
    private let smoothedGain: UnsafeMutablePointer<Float>
    private let micScratch: UnsafeMutablePointer<Float>
    private let referenceScratch: UnsafeMutablePointer<Float>

    /// Complex weights, `[partition * bins + bin]`. Partition 0 is the newest reference
    /// frame, so the partition index doubles as the delay measured in hops.
    private let weightReal: UnsafeMutablePointer<Float>
    private let weightImag: UnsafeMutablePointer<Float>
    /// Ring of the last `partitions` reference spectra. `historyHead` is the slot the
    /// newest frame was written to.
    private let historyReal: UnsafeMutablePointer<Float>
    private let historyImag: UnsafeMutablePointer<Float>
    private var historyHead = 0

    private var window: [Float]
    /// Overlap-add tail carried between frames.
    private var overlap: [Float]

    /// Samples waiting to be framed, and finished samples waiting to be handed back.
    private var micInput: [Float] = []
    private var referenceInput: [Float] = []
    private var output: [Float] = []

    private var adaptedFrames = 0

    // MARK: Tuning

    /// Frames of far-end activity spent converging before the step size drops. ~1 s: the
    /// filter is close enough by then that the remaining work is tracking, not finding.
    private let convergingFrames = 200
    /// Normalised LMS step sizes. The tracking value is deliberately small: what it buys
    /// is a low misadjustment, and misadjustment is what makes the filter hallucinate an
    /// echo out of near-end audio when there is no echo to find — the headphone case.
    private let convergingRate: Float = 0.3
    private let trackingRate: Float = 0.05
    /// Time smoothing on the reference power the regularisation floor is derived from,
    /// and how far below the frame's mean power a bin is allowed to pull the normaliser.
    private let powerSmoothing: Float = 0.85
    private let powerRegularisation: Float = 0.01
    /// Bleeds the weights toward zero on every far-end-active frame, at a ~7 s time
    /// constant. Two jobs: a fit made for the speakers decays instead of suppressing
    /// forever once the user plugs in headphones, and "no echo" stays the resting state
    /// that the filter falls back to whenever the evidence stops arriving.
    private let weightLeak: Float = 0.99965
    /// How much of the estimated echo the post-filter demands to see before it stops
    /// attenuating a bin. Below ~0.3 the nonlinear residue survives; above ~1 the filter
    /// starts biting into narration that shares bins with the playback.
    private let residualFactor: Float = 0.6
    /// Never attenuate below this. Driving bins to true zero produces the warbling
    /// "musical noise" artefact; leaving a floor masks it. -26 dB.
    private let spectralFloor: Float = 0.05
    /// Per-frame smoothing of the gain curve, which also suppresses musical noise.
    private let gainSmoothing: Float = 0.5
    /// Below this RMS a reference frame counts as silence: there is nothing to learn
    /// from, and dither should not drag the fit around. ~-66 dBFS.
    private let referenceSilenceRMS: Float = 0.0005
    /// Adaptation stops when the microphone frame carries more than this share of the
    /// energy of the loudest reference frame it could be echoing — the classic Geigel
    /// test for double talk. Speaker bleed always arrives well below the signal that
    /// produced it, so a microphone within 6 dB of the reference is carrying something
    /// else: the user. Unlike a test built on the filter's own estimate, this one works
    /// from the first frame, when that estimate is still zero.
    private let doubleTalkEnergyRatio: Float = 0.25
    /// Hard ceiling on the total weight energy in a bin, enforced by projection. The
    /// microphone cannot hear the speakers louder than the tap does, so a coupling above
    /// +6 dB is never a real echo path — it is the fit random-walking on whatever the
    /// double-talk test let through. Capping it turns a possible divergence into a
    /// bounded error, which matters because divergence here means a ruined recording.
    private let couplingEnergyCeiling: Float = 4

    init?() {
        bins = fftSize / 2
        activeBins = bins - 1
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        fftSetup = setup

        func allocate(_ count: Int, filledWith value: Float = 0) -> UnsafeMutablePointer<Float> {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count)
            pointer.initialize(repeating: value, count: count)
            return pointer
        }

        micReal = allocate(bins)
        micImag = allocate(bins)
        referenceReal = allocate(bins)
        referenceImag = allocate(bins)
        echoReal = allocate(bins)
        echoImag = allocate(bins)
        stepReal = allocate(bins)
        stepImag = allocate(bins)
        productReal = allocate(bins)
        productImag = allocate(bins)
        referencePower = allocate(bins)
        smoothedPower = allocate(bins)
        scratchBins = allocate(bins)
        echoMagnitude = allocate(bins)
        errorMagnitude = allocate(bins)
        gain = allocate(bins, filledWith: 1)
        smoothedGain = allocate(bins, filledWith: 1)
        micScratch = allocate(fftSize)
        referenceScratch = allocate(fftSize)
        weightReal = allocate(partitions * bins)
        weightImag = allocate(partitions * bins)
        historyReal = allocate(partitions * bins)
        historyImag = allocate(partitions * bins)

        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))
        overlap = [Float](repeating: 0, count: fftSize)

        micInput.reserveCapacity(fftSize * 2)
        referenceInput.reserveCapacity(fftSize * 4)
        output.reserveCapacity(fftSize * 2)
        output.append(contentsOf: repeatElement(0, count: fftSize))
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        for buffer in [
            micReal, micImag, referenceReal, referenceImag,
            echoReal, echoImag, stepReal, stepImag,
            productReal, productImag, referencePower, smoothedPower, scratchBins,
            echoMagnitude, errorMagnitude, gain, smoothedGain,
            micScratch, referenceScratch,
            weightReal, weightImag, historyReal, historyImag,
        ] {
            buffer.deallocate()
        }
    }

    /// Clears every bit of carried state. Called when a recording starts, and around
    /// pause/resume, where the two feeds stop at different moments and would otherwise
    /// come back misaligned.
    func reset() {
        micInput.removeAll(keepingCapacity: true)
        referenceInput.removeAll(keepingCapacity: true)
        output.removeAll(keepingCapacity: true)
        output.append(contentsOf: repeatElement(0, count: fftSize))
        for index in 0..<fftSize { overlap[index] = 0 }
        smoothedGain.update(repeating: 1, count: bins)
        for buffer in [weightReal, weightImag, historyReal, historyImag] {
            buffer.update(repeating: 0, count: partitions * bins)
        }
        smoothedPower.update(repeating: 0, count: bins)
        historyHead = 0
        adaptedFrames = 0
    }

    // MARK: - Feeds

    /// Feeds what the speakers are playing: 48 kHz mono, on the microphone's timeline.
    ///
    /// Call this *before* processing the microphone block it accompanies. The echo of
    /// this audio has not reached the microphone yet, so it belongs in the history for
    /// microphone frames still to come — which is exactly what the partitioned filter
    /// expects.
    func pushReference(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        referenceInput.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
        trimReference()
    }

    /// Both feeds run at 48 kHz wall-clock, so this only trips when one of them stalls
    /// (a dropped ScreenCaptureKit buffer, a hitching timer). Dropping the oldest
    /// reference stops the two sliding permanently out of alignment.
    private func trimReference() {
        let ceiling = fftSize * 4
        if referenceInput.count > ceiling {
            referenceInput.removeFirst(referenceInput.count - ceiling)
        }
    }

    /// Convenience feed for the interleaved buffer ScreenCaptureKit hands over.
    /// Channels are averaged; the echo path sums them acoustically anyway.
    func pushReference(interleaved: UnsafePointer<Float>, channels: Int, frameCount: Int) {
        guard channels > 0, frameCount > 0 else { return }
        if channels == 1 {
            pushReference(interleaved, count: frameCount)
            return
        }
        referenceInput.reserveCapacity(referenceInput.count + frameCount)
        let scale = 1 / Float(channels)
        for frame in 0..<frameCount {
            var sum: Float = 0
            for channel in 0..<channels {
                sum += interleaved[frame * channels + channel]
            }
            referenceInput.append(sum * scale)
        }
        trimReference()
    }

    /// Cleans `count` microphone samples in place.
    ///
    /// Always writes exactly `count` samples, because the caller is mixing them against
    /// a system-audio block of the same length. Analysis needs a full window before it
    /// can return anything, so the first ~19 ms of a recording is padded with silence —
    /// under two video frames at 60 fps, ahead of any narration, and self-correcting.
    func process(mic: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        micInput.append(contentsOf: UnsafeBufferPointer(start: mic, count: count))

        while micInput.count >= fftSize {
            processOneFrame()
            micInput.removeFirst(hop)
        }

        // If the reference feed ran ahead during startup or a timer hitch, drop the
        // stale backlog so partition 0 stays aligned with real speaker-to-mic delays.
        if referenceInput.count > micInput.count + fftSize {
            referenceInput.removeFirst(referenceInput.count - (micInput.count + hop))
        }

        let ready = min(count, output.count)
        for index in 0..<ready {
            mic[index] = output[index]
        }
        for index in ready..<count {
            mic[index] = 0
        }
        output.removeFirst(ready)
    }

    // MARK: - Frame processing

    private func processOneFrame() {
        let referenceLevel = analyseReferenceFrame()

        for index in 0..<fftSize {
            micScratch[index] = micInput[index] * window[index]
        }
        forwardFFT(micScratch, real: micReal, imag: micImag)

        // Measured before the subtraction below overwrites the spectrum: the double-talk
        // test asks about the microphone as it arrived, not what is left of it.
        var micSplit = split(micReal, micImag)
        vDSP_zvmags(&micSplit, 1, scratchBins + 1, 1, vDSP_Length(activeBins))
        var micEnergy: Float = 0
        vDSP_sve(scratchBins + 1, 1, &micEnergy, vDSP_Length(activeBins))

        let loudestReference = estimateEcho()
        // Stage 1: subtract the linear estimate. `micReal`/`micImag` hold the residual
        // from here on — everything the reference could not account for.
        var echo = split(echoReal, echoImag)
        var residual = split(micReal, micImag)
        // `vDSP_zvsub` computes C = A - B. Note that the real-valued `vDSP_vsub` does
        // the opposite — its header carries a "Caution: A and B are swapped!" — so the
        // operand order here is not a copy of the usual one.
        vDSP_zvsub(&residual, 1, &echo, 1, &residual, 1, vDSP_Length(activeBins))

        if referenceLevel > referenceSilenceRMS,
           micEnergy <= doubleTalkEnergyRatio * loudestReference {
            adapt()
        }

        // Stage 2: the post-filter needs both magnitudes.
        vDSP_zvabs(&echo, 1, echoMagnitude + 1, 1, vDSP_Length(activeBins))
        vDSP_zvabs(&residual, 1, errorMagnitude + 1, 1, vDSP_Length(activeBins))
        computeGain()

        // Scaling both parts by the same real gain rescales the bin without touching its
        // phase, which is what keeps the reconstruction free of phase artefacts.
        vDSP_vmul(micReal + 1, 1, smoothedGain + 1, 1, micReal + 1, 1, vDSP_Length(activeBins))
        vDSP_vmul(micImag + 1, 1, smoothedGain + 1, 1, micImag + 1, 1, vDSP_Length(activeBins))

        inverseFFT(micScratch, real: micReal, imag: micImag)

        // Synthesis window + overlap-add. Hann analysis and synthesis at a hop of
        // fftSize / 4 sum to a constant 1.5, so dividing by that restores unity gain.
        let normalization: Float = 1.5
        for index in 0..<fftSize {
            overlap[index] += micScratch[index] * window[index] / normalization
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

    /// Analyses one reference frame into the history ring and returns its RMS. A frame
    /// of zeros goes in when the reference has run dry, which walks the echo estimate —
    /// and with it the suppression — smoothly down to nothing.
    private func analyseReferenceFrame() -> Float {
        historyHead = (historyHead + 1) % partitions
        let offset = historyHead * bins

        guard referenceInput.count >= fftSize else {
            (historyReal + offset).update(repeating: 0, count: bins)
            (historyImag + offset).update(repeating: 0, count: bins)
            return 0
        }

        var level: Float = 0
        vDSP_rmsqv(referenceInput, 1, &level, vDSP_Length(fftSize))

        for index in 0..<fftSize {
            referenceScratch[index] = referenceInput[index] * window[index]
        }
        forwardFFT(referenceScratch, real: referenceReal, imag: referenceImag)
        (historyReal + offset).update(from: referenceReal, count: bins)
        (historyImag + offset).update(from: referenceImag, count: bins)

        referenceInput.removeFirst(hop)
        return level
    }

    /// Echo estimate and per-bin reference power, in one pass over the history. Returns
    /// the energy of the loudest single reference frame in that history, which is what
    /// the double-talk test compares the microphone against.
    private func estimateEcho() -> Float {
        (echoReal + 1).update(repeating: 0, count: activeBins)
        (echoImag + 1).update(repeating: 0, count: activeBins)
        (referencePower + 1).update(repeating: 0, count: activeBins)
        var loudest: Float = 0

        for partition in 0..<partitions {
            var reference = historySplit(partition)
            var weight = weightSplit(partition)
            var estimate = split(echoReal, echoImag)
            vDSP_zvma(&reference, 1, &weight, 1, &estimate, 1, &estimate, 1, vDSP_Length(activeBins))
            vDSP_zvmags(&reference, 1, scratchBins + 1, 1, vDSP_Length(activeBins))
            vDSP_vadd(referencePower + 1, 1, scratchBins + 1, 1, referencePower + 1, 1, vDSP_Length(activeBins))
            var energy: Float = 0
            vDSP_sve(scratchBins + 1, 1, &energy, vDSP_Length(activeBins))
            loudest = max(loudest, energy)
        }

        // Smoothed over time purely so `adapt` has a stable figure to set its
        // regularisation floor from; the step size itself divides by the instantaneous
        // power above.
        var retain = powerSmoothing
        var admit = 1 - powerSmoothing
        vDSP_vsmul(smoothedPower + 1, 1, &retain, smoothedPower + 1, 1, vDSP_Length(activeBins))
        vDSP_vsma(referencePower + 1, 1, &admit, smoothedPower + 1, 1, smoothedPower + 1, 1, vDSP_Length(activeBins))

        return loudest
    }

    /// One normalised least-mean-squares update: `w += rate · conj(x) · residual / power`.
    ///
    /// Because the update is driven by the correlation between the reference and what is
    /// left in the microphone, a narrator — uncorrelated with the playback — adds noise
    /// to the gradient but no bias. Noise alone is enough to matter, though: it
    /// accumulates into a random walk that the leak cannot pull back fast enough, which
    /// is why the caller gates this on the double-talk test rather than adapting on
    /// every far-end-active frame.
    private func adapt() {
        adaptedFrames += 1

        // Normalising by this frame's own reference power is what makes the update move
        // the estimate by exactly `rate · residual`, which is the property the whole
        // thing's stability rests on — so the instantaneous power has to stay the base.
        // What it needs is a floor: a bin that happens to be quiet *this* frame would
        // otherwise earn a colossal weight that detonates the moment the same bin is
        // loud again, and a noise-like reference produces such bins constantly. The
        // floor tracks the frame's mean power, because "unusually quiet" only means
        // anything relative to the rest of the spectrum.
        var meanPower: Float = 0
        vDSP_meanv(smoothedPower + 1, 1, &meanPower, vDSP_Length(activeBins))
        var epsilon = max(meanPower * powerRegularisation, 1e-12)
        vDSP_vsadd(referencePower + 1, 1, &epsilon, scratchBins + 1, 1, vDSP_Length(activeBins))
        vDSP_vdiv(scratchBins + 1, 1, micReal + 1, 1, stepReal + 1, 1, vDSP_Length(activeBins))
        vDSP_vdiv(scratchBins + 1, 1, micImag + 1, 1, stepImag + 1, 1, vDSP_Length(activeBins))
        var rate = adaptedFrames < convergingFrames ? convergingRate : trackingRate
        vDSP_vsmul(stepReal + 1, 1, &rate, stepReal + 1, 1, vDSP_Length(activeBins))
        vDSP_vsmul(stepImag + 1, 1, &rate, stepImag + 1, 1, vDSP_Length(activeBins))

        var leak = weightLeak
        for partition in 0..<partitions {
            var reference = historySplit(partition)
            var step = split(stepReal, stepImag)
            var product = split(productReal, productImag)
            var weight = weightSplit(partition)
            // Conjugating the reference is what makes this a gradient step rather than
            // just another filter: it projects the residual onto the reference, so a
            // residual that does not resemble the reference moves the weight nowhere.
            vDSP_zvmul(&reference, 1, &step, 1, &product, 1, vDSP_Length(activeBins), -1)
            vDSP_vsmul(weight.realp, 1, &leak, weight.realp, 1, vDSP_Length(activeBins))
            vDSP_vsmul(weight.imagp, 1, &leak, weight.imagp, 1, vDSP_Length(activeBins))
            vDSP_zvadd(&weight, 1, &product, 1, &weight, 1, vDSP_Length(activeBins))
        }

        constrainWeightEnergy()
    }

    /// Projects each bin's weights back inside `couplingEnergyCeiling`. Scaling the
    /// whole bin by one factor preserves which partitions carry the delay, so a filter
    /// that was converging keeps its shape and only loses the excess gain.
    private func constrainWeightEnergy() {
        (scratchBins + 1).update(repeating: 0, count: activeBins)
        for partition in 0..<partitions {
            var weight = weightSplit(partition)
            vDSP_zvmags(&weight, 1, productReal + 1, 1, vDSP_Length(activeBins))
            vDSP_vadd(scratchBins + 1, 1, productReal + 1, 1, scratchBins + 1, 1, vDSP_Length(activeBins))
        }

        var needsProjection = false
        for index in 1..<bins {
            let energy = scratchBins[index]
            if energy > couplingEnergyCeiling {
                scratchBins[index] = (couplingEnergyCeiling / energy).squareRoot()
                needsProjection = true
            } else {
                scratchBins[index] = 1
            }
        }
        guard needsProjection else { return }

        for partition in 0..<partitions {
            let weight = weightSplit(partition)
            vDSP_vmul(weight.realp, 1, scratchBins + 1, 1, weight.realp, 1, vDSP_Length(activeBins))
            vDSP_vmul(weight.imagp, 1, scratchBins + 1, 1, weight.imagp, 1, vDSP_Length(activeBins))
        }
    }

    /// Wiener post-filter over the residual, keyed on how much echo was estimated for
    /// each bin. A bin whose residual is small next to its echo estimate is nonlinear
    /// leftovers and gets attenuated; a bin where the residual dominates is near-end
    /// audio and is left alone.
    private func computeGain() {
        let epsilon: Float = 1e-9
        for index in 1..<bins {
            let magnitude = errorMagnitude[index]
            let raw = (magnitude - residualFactor * echoMagnitude[index]) / max(magnitude, epsilon)
            gain[index] = min(1, max(spectralFloor, raw))
        }
        // Slot 0 packs DC and Nyquist together, so it is not a complex bin and takes no
        // part in the fit. Leave it as it came in.
        gain[0] = 1
        smoothedGain[0] = 1

        for index in 1..<bins {
            smoothedGain[index] = gainSmoothing * smoothedGain[index]
                + (1 - gainSmoothing) * gain[index]
        }
    }

    // MARK: - Split-complex views

    /// Every view skips index 0, which is the packed DC/Nyquist slot rather than a bin.
    private func split(
        _ real: UnsafeMutablePointer<Float>,
        _ imag: UnsafeMutablePointer<Float>
    ) -> DSPSplitComplex {
        DSPSplitComplex(realp: real + 1, imagp: imag + 1)
    }

    private func historySplit(_ partition: Int) -> DSPSplitComplex {
        // Partition 0 is the newest frame, so the index counts backwards in time.
        let slot = ((historyHead - partition) % partitions + partitions) % partitions
        return split(historyReal + slot * bins, historyImag + slot * bins)
    }

    private func weightSplit(_ partition: Int) -> DSPSplitComplex {
        split(weightReal + partition * bins, weightImag + partition * bins)
    }

    // MARK: - FFT

    private func forwardFFT(
        _ samples: UnsafeMutablePointer<Float>,
        real: UnsafeMutablePointer<Float>,
        imag: UnsafeMutablePointer<Float>
    ) {
        var target = DSPSplitComplex(realp: real, imagp: imag)
        samples.withMemoryRebound(to: DSPComplex.self, capacity: bins) { complex in
            vDSP_ctoz(complex, 2, &target, 1, vDSP_Length(bins))
        }
        vDSP_fft_zrip(fftSetup, &target, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    private func inverseFFT(
        _ samples: UnsafeMutablePointer<Float>,
        real: UnsafeMutablePointer<Float>,
        imag: UnsafeMutablePointer<Float>
    ) {
        var source = DSPSplitComplex(realp: real, imagp: imag)
        vDSP_fft_zrip(fftSetup, &source, 1, log2n, FFTDirection(FFT_INVERSE))
        samples.withMemoryRebound(to: DSPComplex.self, capacity: bins) { complex in
            vDSP_ztoc(&source, 1, complex, 2, vDSP_Length(bins))
        }
        // `vDSP_fft_zrip` scales the forward pass by 2 and leaves the inverse unscaled,
        // so a round trip comes back 2N times too loud.
        var scale = 1 / Float(2 * fftSize)
        vDSP_vsmul(samples, 1, &scale, samples, 1, vDSP_Length(fftSize))
    }
}
