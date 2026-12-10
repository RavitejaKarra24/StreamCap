import AVKit
import SwiftUI

/// Which recording the trim sheet is open for.
struct TrimRequest: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Picks the part of a recording to keep.
///
/// The sheet only chooses a range. Cutting is `PostRenderer`'s job, and it writes a
/// copy — the original recording is never shortened.
struct TrimSheet: View {
    let url: URL
    /// Whether the current polish settings would change anything, which decides
    /// whether offering to apply them makes sense.
    let polishAvailable: Bool
    let onTrim: (ClosedRange<Double>, _ applyingPolish: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var playback = TrimPlayback()
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var applyPolish = false

    /// Shorter than this is a slip of the hand, and the renderer rejects an empty range.
    static let minimumLength: Double = 0.2

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Trim recording")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text(url.lastPathComponent)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            PlayerSurface(player: playback.player)
                .frame(width: 600, height: 338)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if playback.duration > 0 {
                TrimRangeSlider(
                    start: $start,
                    end: $end,
                    duration: playback.duration,
                    playhead: playback.currentTime,
                    minimumLength: Self.minimumLength,
                    onScrub: { playback.scrub(to: $0) }
                )
                .frame(height: 34)

                HStack(spacing: 12) {
                    Button {
                        playback.togglePlayback(from: start, to: end)
                    } label: {
                        Label(
                            playback.isPlaying ? "Pause" : "Play selection",
                            systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
                        )
                    }
                    .keyboardShortcut(.space, modifiers: [])

                    Spacer()

                    Text("\(start.trimClockString) – \(end.trimClockString)")
                        .foregroundStyle(.secondary)
                    Text("Keeps \((end - start).trimClockString)")
                        .fontWeight(.semibold)
                }
                .font(.system(size: 12, design: .monospaced))
            } else if let error = playback.loadError {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 34)
            }

            Toggle("Also apply the current Cinematic polish settings", isOn: $applyPolish)
                .font(.system(size: 12))
                .disabled(!polishAvailable)
                .help(polishAvailable
                    ? "Bakes the effects into the trimmed copy."
                    : "Switch on at least one effect under Cinematic polish first.")

            HStack {
                Text("Saves a copy next to the original, which stays as it is.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Trimmed Copy") {
                    onTrim(start...end, applyPolish && polishAvailable)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 640)
        .task {
            await playback.load(url)
            end = playback.duration
        }
        .onDisappear { playback.stop() }
    }

    /// Saving the whole clip untouched would only make a slow duplicate.
    private var canSave: Bool {
        guard playback.duration > 0, end - start >= Self.minimumLength else { return false }
        return applyPolish && polishAvailable
            || start > 0.01
            || end < playback.duration - 0.01
    }
}

// MARK: - Playback

/// The player behind the sheet: loads the file, follows the playhead, and stops
/// playback at the end handle so "Play selection" plays what will be kept.
@MainActor
private final class TrimPlayback: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var loadError: String?

    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var stopTime: Double = .infinity
    private var seekGeneration: UInt64 = 0
    private var isStopped = false

    func load(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        guard let loaded = try? await asset.load(.duration), loaded.seconds.isFinite, loaded.seconds > 0 else {
            loadError = "This recording could not be opened."
            return
        }
        guard !Task.isCancelled, !isStopped else { return }
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        duration = loaded.seconds

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pause()
            }
        }

        let interval = CMTime(value: 1, timescale: 30)
        observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                self.currentTime = seconds
                if self.isPlaying, self.player.rate > 0, seconds >= self.stopTime {
                    self.pause()
                }
            }
        }
    }

    /// Shows the frame at `time` while a handle is being dragged.
    func scrub(to time: Double) {
        pause()
        currentTime = time
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePlayback(from start: Double, to end: Double) {
        if isPlaying {
            pause()
            return
        }
        stopTime = end
        // Resume where the playhead is if that is inside the selection; otherwise a
        // second press would replay nothing.
        let resume = currentTime >= start && currentTime < end - 0.1 ? currentTime : start
        seekGeneration &+= 1
        let generation = seekGeneration
        isPlaying = true
        // Wait for the exact seek to land before starting playback so the periodic
        // observer does not see the pre-seek timestamp (`>= stopTime`) and auto-pause.
        player.seek(
            to: CMTime(seconds: resume, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.seekGeneration == generation, self.isPlaying, !self.isStopped else {
                    return
                }
                self.player.play()
            }
        }
    }

    func stop() {
        isStopped = true
        pause()
        if let observer {
            player.removeTimeObserver(observer)
        }
        observer = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player.replaceCurrentItem(with: nil)
    }

    private func pause() {
        seekGeneration &+= 1
        player.pause()
        isPlaying = false
    }
}

/// `AVPlayerView` with its own controls hidden: the sheet's slider is the transport.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

// MARK: - Range slider

/// A track with a handle at each end of the part to keep.
private struct TrimRangeSlider: View {
    @Binding var start: Double
    @Binding var end: Double
    let duration: Double
    let playhead: Double
    let minimumLength: Double
    let onScrub: (Double) -> Void

    private let handleWidth: CGFloat = 12

    var body: some View {
        GeometryReader { geometry in
            // Handles sit outside the selection, so the usable track is narrower than
            // the view by one handle on each side.
            let track = max(geometry.size.width - handleWidth * 2, 1)
            let startX = CGFloat(start / duration) * track
            let endX = CGFloat(end / duration) * track

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.08))

                // The kept range.
                Rectangle()
                    .fill(Color.accentColor.opacity(0.28))
                    .frame(width: max(endX - startX, 0))
                    .offset(x: startX + handleWidth)

                if playhead >= start, playhead <= end {
                    Rectangle()
                        .fill(Color.primary.opacity(0.9))
                        .frame(width: 2)
                        .offset(x: handleWidth + CGFloat(playhead / duration) * track - 1)
                        .allowsHitTesting(false)
                }

                handle(systemName: "chevron.compact.left")
                    .offset(x: startX)
                    .gesture(drag(track: track, leading: true))
                    .accessibilityLabel("Trim start")
                    .accessibilityValue(start.trimClockString)

                handle(systemName: "chevron.compact.right")
                    .offset(x: endX + handleWidth)
                    .gesture(drag(track: track, leading: false))
                    .accessibilityLabel("Trim end")
                    .accessibilityValue(end.trimClockString)
            }
            .coordinateSpace(name: "trim-track")
        }
    }

    private func handle(systemName: String) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color.accentColor)
            .frame(width: handleWidth)
            .overlay(
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            )
            .contentShape(Rectangle().inset(by: -6))
    }

    private func drag(track: CGFloat, leading: Bool) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("trim-track"))
            .onChanged { value in
                // The pointer's position along the usable track, as a time.
                let x = value.location.x - handleWidth
                let time = Double(min(max(x / track, 0), 1)) * duration
                if leading {
                    start = max(0, min(time, end - minimumLength))
                    onScrub(start)
                } else {
                    end = min(duration, max(time, start + minimumLength))
                    onScrub(end)
                }
            }
    }
}

private extension Double {
    /// `0:07.4` — tenths matter when choosing where a cut lands.
    var trimClockString: String {
        let tenths = Int((Swift.max(self, 0) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }
}
