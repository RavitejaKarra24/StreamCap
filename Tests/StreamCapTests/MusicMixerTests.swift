import AVFoundation
import XCTest
@testable import StreamCap

final class MusicMixerTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("streamcap-music-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// One second of a 220 Hz tone — shorter than the recording, so it has to loop.
    private func makeMusic() throws -> URL {
        let url = directory.appendingPathComponent("music.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        for channel in 0..<2 {
            let samples = try XCTUnwrap(buffer.floatChannelData)[channel]
            for index in 0..<44_100 {
                samples[index] = Float(sin(2 * .pi * 220 * Double(index) / 44_100)) * 0.3
            }
        }
        try file.write(from: buffer)
        return url
    }

    func testMusicIsMixedInAndTheVideoIsCopiedUntouched() async throws {
        let video = directory.appendingPathComponent("recording.mp4")
        try TestMovie.write(to: video, seconds: 2, withAudio: true)
        let destination = directory.appendingPathComponent("recording.music.mp4")

        try await MusicMixer.mix(video: video, music: try makeMusic(), destination: destination)

        let source = AVURLAsset(url: video)
        let output = AVURLAsset(url: destination)
        let sourceTracks = try await source.loadTracks(withMediaType: .video)
        let outputTracks = try await output.loadTracks(withMediaType: .video)
        let sourceVideo = try XCTUnwrap(sourceTracks.first)
        let outputVideo = try XCTUnwrap(outputTracks.first)

        // Byte-identical compressed video is the proof that nothing was re-encoded.
        let sourceBytes = try await sourceVideo.load(.totalSampleDataLength)
        let outputBytes = try await outputVideo.load(.totalSampleDataLength)
        XCTAssertEqual(outputBytes, sourceBytes, "the video was re-encoded instead of copied")

        let audio = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1, "narration and music should be mixed into one track")
        let audioTrack = try XCTUnwrap(audio.first)
        let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(audioDuration, 2, accuracy: 0.2, "the music did not loop to cover the recording")
    }

    func testMusicWithoutNarrationStillWorks() async throws {
        let video = directory.appendingPathComponent("silent.mp4")
        try TestMovie.write(to: video, seconds: 1)
        let destination = directory.appendingPathComponent("silent.music.mp4")

        try await MusicMixer.mix(video: video, music: try makeMusic(), destination: destination)

        let audio = try await AVURLAsset(url: destination).loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
    }
}
