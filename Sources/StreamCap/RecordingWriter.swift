import AVFoundation
import CoreVideo
import Foundation
import VideoToolbox

/// The live recorder's file and encoder configuration, also exercised with synthetic
/// screen frames so fragment-boundary failures need no capture permissions to test.
struct RecordingWriter {
    let writer: AVAssetWriter
    let videoInput: AVAssetWriterInput
    let audioInput: AVAssetWriterInput?
    let pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor

    init(url: URL, width: Int, height: Int, fps: Int, codec: VideoCodecOption, includesAudio: Bool) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Without periodic fragments the moov atom is only written at the end, so a crash
        // or forced quit leaves an unplayable file. Fragments cap that loss at a few seconds.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: codec.outputSettings(
                width: width,
                height: height,
                fps: fps,
                // Screen updates arrive in bursts with idle gaps. Reordered frames can
                // cross movie-fragment boundaries and fail the writer with -16341.
                allowsFrameReordering: false
            )
        )
        videoInput.expectsMediaDataInRealTime = true

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        // Use AAC with explicit layout. AVAssetWriter drops the track if zero samples arrive.
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput), !includesAudio || writer.canAdd(audioInput) else {
            throw ScreenRecorderError.writerFailed("Inputs rejected by AVAssetWriter.")
        }
        writer.add(videoInput)
        if includesAudio {
            writer.add(audioInput)
        }

        guard writer.startWriting() else {
            throw ScreenRecorderError.writerFailed(writer.error?.localizedDescription ?? "Unknown writer error")
        }

        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = includesAudio ? audioInput : nil
        self.pixelAdaptor = adaptor
    }
}

extension VideoCodecOption {
    /// `AVAssetWriterInput` video settings shared by the live recorder and the
    /// post-recording renderer, so both encode a given codec the same way.
    func outputSettings(width: Int, height: Int, fps: Int, allowsFrameReordering: Bool) -> [String: Any] {
        let codecType: AVVideoCodecType
        let profile: String
        switch self {
        case .h264:
            codecType = .h264
            profile = AVVideoProfileLevelH264HighAutoLevel
        case .hevc:
            codecType = .hevc
            profile = kVTProfileLevel_HEVC_Main_AutoLevel as String
        }
        return [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(width * height) * bitsPerPixel),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: allowsFrameReordering,
                AVVideoProfileLevelKey: profile,
            ] as [String: Any],
        ]
    }
}
