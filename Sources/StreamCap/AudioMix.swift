import Accelerate
import CoreMedia
import Foundation

/// The recorder's audio format and the pure, allocation-free pieces of its mix.
///
/// Every recording is written as 48 kHz interleaved stereo Float32, and these run on
/// each audio callback — roughly a hundred times a second — so they write straight
/// into the sample buffer's own memory instead of building intermediate arrays.
/// Pure so they can be tested without a microphone or a screen-recording grant.
enum AudioMix {
    static let sampleRate: Double = 48_000
    static let channels = 2

    /// Built once: the format never changes, and creating a description per buffer
    /// was the bulk of the per-callback allocation.
    private static let stereoFormat: CMAudioFormatDescription? = {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        return description
    }()

    /// A sample buffer of `frameCount` interleaved stereo frames, filled in place by
    /// `fill`. `fill` must write all `frameCount * channels` samples.
    static func makeSampleBuffer(
        frameCount: Int,
        presentationTime: CMTime,
        fill: (UnsafeMutablePointer<Float>) -> Void
    ) -> CMSampleBuffer? {
        guard frameCount > 0, let format = stereoFormat else { return nil }
        let byteCount = frameCount * channels * MemoryLayout<Float>.size

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }

        var data: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &data
        ) == noErr, let data else { return nil }
        data.withMemoryRebound(to: Float.self, capacity: frameCount * channels, fill)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    /// Writes `system · systemGain + mic · micGain` into `destination` as interleaved
    /// stereo, clamped to ±1. `system` is interleaved stereo, or `nil` for none; `mic`
    /// is mono and lands on both channels.
    ///
    /// - Returns: whether any sample had to be clamped, i.e. the mix clipped.
    @discardableResult
    static func mix(
        system: UnsafePointer<Float>?,
        systemGain: Float,
        mic: UnsafePointer<Float>,
        micGain: Float,
        frameCount: Int,
        into destination: UnsafeMutablePointer<Float>
    ) -> Bool {
        var clipped = false
        func store(_ sample: Float, at index: Int) {
            if sample > 1 {
                destination[index] = 1
                clipped = true
            } else if sample < -1 {
                destination[index] = -1
                clipped = true
            } else {
                destination[index] = sample
            }
        }

        for frame in 0..<frameCount {
            let voice = mic[frame] * micGain
            for channel in 0..<channels {
                let index = frame * channels + channel
                if let system {
                    store(system[index] * systemGain + voice, at: index)
                } else {
                    store(voice, at: index)
                }
            }
        }
        return clipped
    }
}

extension AudioLevelSample {
    /// RMS and peak of `count` samples, using Accelerate.
    static func measure(_ samples: UnsafePointer<Float>, count: Int) -> AudioLevelSample {
        guard count > 0 else { return .silent }
        var rms: Float = 0
        var peak: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        return AudioLevelSample(rms: rms, peak: peak)
    }
}

/// A growable scratch buffer reused across audio callbacks, so the hot path does not
/// allocate. Not thread-safe: each owner uses its own from one serial queue.
final class FloatScratch {
    private var storage: UnsafeMutablePointer<Float>
    private var capacity: Int

    init(capacity: Int = 4_096) {
        self.capacity = max(capacity, 1)
        storage = .allocate(capacity: self.capacity)
    }

    deinit {
        storage.deallocate()
    }

    /// Room for at least `count` floats. Contents are unspecified.
    func pointer(count: Int) -> UnsafeMutablePointer<Float> {
        if count > capacity {
            storage.deallocate()
            capacity = count
            storage = .allocate(capacity: count)
        }
        return storage
    }
}
