import AVFoundation
import CoreVideo
import XCTest
@testable import StreamCap

final class RecordingWriterTests: XCTestCase {
    /// ScreenCaptureKit supplies host-clock timestamps and stops supplying complete
    /// frames when the screen is idle. Exercise several movie fragments with those
    /// gaps, rather than only a short fixed-rate clip that ends before fragmentation.
    func testSparseScreenFramesProducePlayableVideoOnlyFragments() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("screen.mp4")
        let recording = try RecordingWriter(
            url: url, width: 320, height: 240, fps: 60, codec: .h264, includesAudio: false
        )
        let writer = recording.writer
        defer {
            if writer.status == .writing { writer.cancelWriting() }
        }
        XCTAssertNil(recording.audioInput)
        let origin = CMTime(seconds: 500_000, preferredTimescale: 1_000_000_000)
        writer.startSession(atSourceTime: origin)
        let context = RenderContext()
        var lastTime = CMTime.zero
        for index in 0..<480 {
            // Bursts of screen updates separated by idle periods, for 120 s of media.
            let seconds = Double(index / 12) * 3 + Double(index % 12) / 60
            let pts = CMTimeAdd(origin, CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
            let deadline = Date().addingTimeInterval(10)
            while !recording.videoInput.isReadyForMoreMediaData, writer.status == .writing, Date() < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard writer.status == .writing else {
                XCTFail("Writer failed across a fragment boundary: \(String(describing: writer.error))")
                return
            }
            XCTAssertTrue(recording.videoInput.isReadyForMoreMediaData)
            let buffer = try XCTUnwrap(context.makeBuffer(width: 320, height: 240))
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(index % 255), CVPixelBufferGetBytesPerRow(buffer) * 240)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard recording.pixelAdaptor.append(buffer, withPresentationTime: pts) else {
                XCTFail("Append failed: \(String(describing: writer.error))")
                return
            }
            lastTime = CMTimeSubtract(pts, origin)
        }
        recording.videoInput.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        guard writer.status == .completed else { return }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, lastTime.seconds, accuracy: 0.1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
        let videos = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(videos.count, 1)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(videos.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var decoded = 0
        while autoreleasepool(invoking: { () -> Bool in
            guard output.copyNextSampleBuffer() != nil else { return false }
            decoded += 1
            return true
        }) {}
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        XCTAssertEqual(decoded, 480)
    }
}
