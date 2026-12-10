import AVFoundation
import Foundation

/// Lays a background music track under a finished recording.
///
/// Done as a separate composition pass rather than inside `PostRenderer` on purpose:
/// mixing two audio tracks is exactly what `AVMutableComposition` and `AVAudioMix`
/// exist for, and reimplementing ducking and sample-rate matching by hand in the
/// render loop would be a lot of code to get subtly wrong.
enum MusicMixer {
    enum MixError: LocalizedError {
        case noAudioInMusicFile
        case exportFailed(String)
        case exportUnavailable

        var errorDescription: String? {
            switch self {
            case .noAudioInMusicFile:
                return "That file has no audio track StreamCap can use."
            case .exportFailed(let message):
                return "Could not add the music: \(message)"
            case .exportUnavailable:
                return "This system could not start an audio export session."
            }
        }
    }

    /// Combines `video` with `music`, writing to `destination`.
    ///
    /// - Parameter musicVolume: 0…1. The default sits well under the narration —
    ///   music that competes with a voice makes a tutorial harder to follow, not
    ///   more polished.
    static func mix(
        video: URL,
        music: URL,
        destination: URL,
        musicVolume: Float = 0.18
    ) async throws {
        let videoAsset = AVURLAsset(url: video)
        let musicAsset = AVURLAsset(url: music)

        let composition = AVMutableComposition()
        let duration = try await videoAsset.load(.duration)
        guard duration.isNumeric, duration > .zero else {
            throw MixError.exportFailed("the video has no readable duration")
        }
        let fullRange = CMTimeRange(start: .zero, duration: duration)

        // Video, copied through untouched.
        if let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first,
           let track = composition.addMutableTrack(
               withMediaType: .video,
               preferredTrackID: kCMPersistentTrackID_Invalid
           )
        {
            try track.insertTimeRange(fullRange, of: sourceVideo, at: .zero)
            track.preferredTransform = try await sourceVideo.load(.preferredTransform)
        }

        // The recording's own audio, if it has any.
        var narrationTrack: AVMutableCompositionTrack?
        if let sourceAudio = try await videoAsset.loadTracks(withMediaType: .audio).first,
           let track = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           )
        {
            try track.insertTimeRange(fullRange, of: sourceAudio, at: .zero)
            narrationTrack = track
        }

        guard let sourceMusic = try await musicAsset.loadTracks(withMediaType: .audio).first else {
            throw MixError.noAudioInMusicFile
        }
        guard let musicTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MixError.exportFailed("could not add a music track")
        }

        // Loop the music to cover the recording; a track that stops halfway through
        // sounds like a mistake rather than a choice.
        let musicDuration = try await musicAsset.load(.duration)
        guard musicDuration.seconds > 0.1 else { throw MixError.noAudioInMusicFile }
        var cursor = CMTime.zero
        while cursor < duration {
            let remaining = duration - cursor
            let chunk = min(remaining, musicDuration)
            try musicTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: chunk),
                of: sourceMusic,
                at: cursor
            )
            cursor = cursor + chunk
        }

        let audioMix = AVMutableAudioMix()
        var parameters: [AVAudioMixInputParameters] = []

        let musicParameters = AVMutableAudioMixInputParameters(track: musicTrack)
        musicParameters.setVolume(musicVolume, at: .zero)
        // Fade the last two seconds out rather than cutting the music dead.
        let fadeStart = max(.zero, duration - CMTime(seconds: 2, preferredTimescale: 600))
        musicParameters.setVolumeRamp(
            fromStartVolume: musicVolume,
            toEndVolume: 0,
            timeRange: CMTimeRange(start: fadeStart, end: duration)
        )
        parameters.append(musicParameters)

        if let narrationTrack {
            let narrationParameters = AVMutableAudioMixInputParameters(track: narrationTrack)
            narrationParameters.setVolume(1, at: .zero)
            parameters.append(narrationParameters)
        }
        audioMix.inputParameters = parameters

        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw MixError.exportUnavailable
        }
        try? FileManager.default.removeItem(at: destination)
        export.outputURL = destination
        export.outputFileType = .mp4
        export.audioMix = audioMix
        export.shouldOptimizeForNetworkUse = true

        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw MixError.exportFailed(export.error?.localizedDescription ?? "export did not complete")
        }
    }
}
