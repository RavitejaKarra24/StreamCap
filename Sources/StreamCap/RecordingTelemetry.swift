import Foundation

/// Fast-changing recording values observed only by the small live UI surfaces.
/// Keeping them separate from `AppState` prevents the full settings panel from
/// being invalidated for every meter and elapsed-time update.
@MainActor
final class RecordingTelemetry: ObservableObject {
    @Published var elapsed: TimeInterval = 0
    @Published var microphoneLevel = AudioLevelSample.silent
    @Published var systemAudioLevel = AudioLevelSample.silent
    @Published var microphoneHealth: AudioSignalHealth = .listening
    @Published var systemAudioHealth: AudioSignalHealth = .inactive
    @Published var mixedAudioIsClipping = false
}
