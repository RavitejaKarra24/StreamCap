import AVFoundation
import CoreImage
import XCTest
@testable import StreamCap

/// Writes short synthetic MP4s for the render and export tests, so they need no
/// camera, microphone, or screen-recording grant.
enum TestMovie {
    /// Frames show a bright square sliding left to right, so a render that drops,
    /// reorders, or wrongly blends frames is visible in the output. With `withAudio`
    /// the file also carries a quiet 440 Hz stereo tone for its whole length.
    static func write(
        to url: URL,
        seconds: Double,
        fps: Int = 24,
        width: Int = 320,
        height: Int = 240,
        withAudio: Bool = false
    ) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ]
        )
        // With two tracks, an offline writer holds one input back until the other
        // catches up, and a single-threaded fixture that waits on either one can
        // deadlock. Real-time mode drops that interleaving wait.
        input.expectsMediaDataInRealTime = withAudio
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)

        var audioInput: AVAssetWriterInput?
        if withAudio {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
            ])
            audio.expectsMediaDataInRealTime = true
            writer.add(audio)
            audioInput = audio
        }

        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let context = CIContext()
        let frameCount = Int(seconds * Double(fps))
        let side = CGFloat(min(width, height)) / 6
        for frame in 0..<frameCount {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &buffer
            )
            guard let buffer else { throw XCTSkip("could not allocate a pixel buffer") }

            let progress = CGFloat(frame) / CGFloat(max(frameCount - 1, 1))
            let square = CIImage(color: CIColor.white).cropped(to: CGRect(
                x: progress * (CGFloat(width) - side), y: (CGFloat(height) - side) / 2,
                width: side, height: side
            ))
            let background = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1))
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            context.render(square.composited(over: background), to: buffer)

            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.005)
            }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))

            // Exactly this frame's duration of tone, so the tracks stay interleaved.
            if let audioInput {
                let frames = 48_000 / fps
                let start = frame * frames
                let tone = try XCTUnwrap(AudioMix.makeSampleBuffer(
                    frameCount: frames,
                    presentationTime: CMTime(value: CMTimeValue(start), timescale: 48_000)
                ) { pointer in
                    for index in 0..<frames {
                        let value = Float(sin(2 * .pi * 440 * Double(start + index) / 48_000)) * 0.2
                        pointer[index * 2] = value
                        pointer[index * 2 + 1] = value
                    }
                })
                while !audioInput.isReadyForMoreMediaData {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                audioInput.append(tone)
            }
        }
        input.markAsFinished()
        audioInput?.markAsFinished()

        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        guard finished.wait(timeout: .now() + 30) == .success else {
            throw XCTSkip("fixture writer timed out")
        }
        XCTAssertEqual(writer.status, .completed, "fixture writer failed: \(String(describing: writer.error))")
    }
}
