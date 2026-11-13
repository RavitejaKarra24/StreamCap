import AppKit
import Foundation

/// What the pointer did during a recording, written alongside the MP4.
///
/// This is the piece that makes post-recording polish possible at all. Effects like
/// auto-zoom need *lookahead* — easing into a zoom has to begin before the click that
/// motivates it — which is impossible while capturing live. Recording where the cursor
/// went and when it was clicked lets `PostRenderer` compute those effects afterwards,
/// when the whole timeline is known.
///
/// Coordinates are normalised 0…1 within the recorded area, with a top-left origin, so
/// they survive any output resolution and drop straight into video space.
struct CursorTrackFile: Codable {
    struct Sample: Codable {
        /// Seconds from the start of the recording, with paused spans removed.
        let t: Double
        let x: Double
        let y: Double
    }

    struct Click: Codable {
        enum Kind: String, Codable {
            case left, right, other, scroll
        }

        let t: Double
        let x: Double
        let y: Double
        let kind: Kind
    }

    /// Bumped when the shape changes so an old sidecar is ignored rather than
    /// misinterpreted.
    static let currentVersion = 1

    let version: Int
    /// The recorded area in points, so a renderer can reason about real distances.
    let contentWidth: Double
    let contentHeight: Double
    let duration: Double
    let samples: [Sample]
    let clicks: [Click]

    /// The sidecar path for a given recording: same name, `.json` instead of `.mp4`.
    static func url(for movieURL: URL) -> URL {
        movieURL.deletingPathExtension().appendingPathExtension("json")
    }

    static func load(for movieURL: URL) -> CursorTrackFile? {
        let url = Self.url(for: movieURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let track = try? JSONDecoder().decode(CursorTrackFile.self, from: data),
              track.version == Self.currentVersion
        else { return nil }
        return track
    }

    func write(for movieURL: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(for: movieURL), options: .atomic)
    }

    /// The track for a copy of the recording cut down to `start…end`, with times
    /// rebased so the copy's first frame is zero. Lets a trimmed copy be polished
    /// later exactly like an original.
    func trimmed(from start: Double, to end: Double) -> CursorTrackFile {
        let lower = max(0, start)
        let upper = min(end, duration)
        return CursorTrackFile(
            version: version,
            contentWidth: contentWidth,
            contentHeight: contentHeight,
            duration: max(0, upper - lower),
            samples: samples
                .filter { $0.t >= lower && $0.t <= upper }
                .map { Sample(t: $0.t - lower, x: $0.x, y: $0.y) },
            clicks: clicks
                .filter { $0.t >= lower && $0.t <= upper }
                .map { Click(t: $0.t - lower, x: $0.x, y: $0.y, kind: $0.kind) }
        )
    }
}

/// Samples the pointer while recording.
///
/// **No Accessibility grant is required.** Mouse events are readable through
/// `NSEvent.addGlobalMonitorForEvents` and `CGEvent` location without one — it is
/// *keyboard* events that need the grant. That is why this records clicks and movement
/// but not keystrokes: a keystroke overlay would cost StreamCap a fourth privacy
/// prompt, which is a separate decision from this one.
@MainActor
final class CursorTracker {
    private let state = CursorTrackState()
    private var monitors: [Any] = []
    private var timer: DispatchSourceTimer?
    private var contentPointSize: CGSize = .zero

    private let sampleQueue = DispatchQueue(label: "com.streamcap.cursor-track")
    private let sampleInterval: TimeInterval = 1.0 / 60.0

    /// Begins sampling. `contentFrame` is the recorded area in AppKit points.
    func start(contentFrame: CGRect) {
        stop()
        guard contentFrame.width > 1, contentFrame.height > 1 else { return }

        // AppKit is bottom-left origin; Core Graphics (which `CGEvent.location` uses)
        // is top-left, measured from the *primary* display. Converting once here means
        // the 60 Hz sampler does no coordinate work and touches no main-actor state.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? contentFrame.maxY
        state.begin(contentFrameCG: CGRect(
            x: contentFrame.minX,
            y: primaryHeight - contentFrame.maxY,
            width: contentFrame.width,
            height: contentFrame.height
        ))
        contentPointSize = contentFrame.size

        installMonitors()
        startTimer()
    }

    func pause() {
        state.pause()
    }

    func resume() {
        state.resume()
    }

    /// Stops sampling and writes the sidecar next to `movieURL`.
    ///
    /// Returns the sidecar URL, or `nil` if nothing useful was captured or the write
    /// failed — a missing sidecar only means "no polish available", never a lost
    /// recording, so failures here are deliberately non-fatal.
    @discardableResult
    func finish(movieURL: URL) -> URL? {
        let captured = state.end()
        stop()

        // A pointer that never moved leaves a single sample, and that is still a track.
        guard !captured.samples.isEmpty || !captured.clicks.isEmpty, captured.duration > 0.1 else {
            return nil
        }

        let file = CursorTrackFile(
            version: CursorTrackFile.currentVersion,
            contentWidth: Double(contentPointSize.width),
            contentHeight: Double(contentPointSize.height),
            duration: captured.duration,
            samples: captured.samples,
            clicks: captured.clicks
        )
        do {
            try file.write(for: movieURL)
            return CursorTrackFile.url(for: movieURL)
        } catch {
            NSLog("StreamCap: could not write cursor track: %@", error.localizedDescription)
            return nil
        }
    }

    /// Stops sampling and discards whatever was captured.
    func stop() {
        timer?.cancel()
        timer = nil
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
        _ = state.end()
    }

    // MARK: - Internals

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now(), repeating: sampleInterval, leeway: .milliseconds(2))
        // `CGEvent(source:)?.location` is thread-safe and needs no permission, and the
        // state is lock-protected, so sampling never wakes the main thread — 60 times
        // a second for the whole recording.
        timer.setEventHandler { [state] in
            guard let location = CGEvent(source: nil)?.location else { return }
            state.recordSample(at: location)
        }
        timer.resume()
        self.timer = timer
    }

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        // Global monitors observe *other* apps, which is exactly right: a click inside
        // StreamCap's own control panel is not part of the demonstration.
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [state] event in
            let kind: CursorTrackFile.Click.Kind
            switch event.type {
            case .leftMouseDown: kind = .left
            case .rightMouseDown: kind = .right
            case .scrollWheel: kind = .scroll
            default: kind = .other
            }
            guard let location = CGEvent(source: nil)?.location else { return }
            state.recordClick(at: location, kind: kind)
        }
        if let monitor {
            monitors.append(monitor)
        }
    }
}

/// Everything the sampler reads and writes, behind one lock, so the timer queue and
/// the event monitor can both record without hopping to the main actor.
private final class CursorTrackState: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [CursorTrackFile.Sample] = []
    private var clicks: [CursorTrackFile.Click] = []
    /// The recorded area in Core Graphics space (top-left origin).
    private var contentFrameCG: CGRect = .zero
    /// Same active-time bookkeeping the elapsed clock uses: paused spans are excluded
    /// so sidecar timestamps line up with the recorder's presentation timestamps,
    /// which have `accumulatedPauseDuration` subtracted out.
    private var segmentStartedAt: TimeInterval?
    private var elapsedBeforeSegment: TimeInterval = 0
    private var isRunning = false

    func begin(contentFrameCG: CGRect) {
        lock.lock()
        defer { lock.unlock() }
        self.contentFrameCG = contentFrameCG
        samples.removeAll()
        clicks.removeAll()
        elapsedBeforeSegment = 0
        segmentStartedAt = ProcessInfo.processInfo.systemUptime
        isRunning = true
    }

    func pause() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning, let started = segmentStartedAt else { return }
        elapsedBeforeSegment += ProcessInfo.processInfo.systemUptime - started
        segmentStartedAt = nil
    }

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning, segmentStartedAt == nil else { return }
        segmentStartedAt = ProcessInfo.processInfo.systemUptime
    }

    /// Stops recording and hands back what was captured.
    func end() -> (samples: [CursorTrackFile.Sample], clicks: [CursorTrackFile.Click], duration: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        let duration = currentTime()
        isRunning = false
        segmentStartedAt = nil
        return (samples, clicks, duration)
    }

    func recordSample(at location: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        // Paused: the clock is frozen, so a sample here would pile onto one timestamp.
        guard isRunning, segmentStartedAt != nil, let point = normalize(location) else { return }
        // The pointer sits still for most of a recording. A sample means "it moved
        // here", so repeats add nothing but sidecar size — and the track is now
        // written for every recording, not only polished ones.
        if let last = samples.last, last.x == point.x, last.y == point.y { return }
        samples.append(CursorTrackFile.Sample(t: currentTime(), x: point.x, y: point.y))
    }

    func recordClick(at location: CGPoint, kind: CursorTrackFile.Click.Kind) {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning, segmentStartedAt != nil, let point = normalize(location) else { return }
        let click = CursorTrackFile.Click(t: currentTime(), x: point.x, y: point.y, kind: kind)
        // Scroll wheels fire continuously; one zoom trigger per burst is plenty.
        if kind == .scroll, let last = clicks.last, last.kind == .scroll, click.t - last.t < 0.5 {
            return
        }
        clicks.append(click)
    }

    /// Must hold `lock`.
    private func currentTime() -> TimeInterval {
        let active = segmentStartedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        return elapsedBeforeSegment + active
    }

    /// Converts a Core Graphics screen point into 0…1 within the recorded area.
    /// Returns `nil` when the pointer is outside it — off-target movement should not
    /// drag a zoom across the frame. Must hold `lock`.
    private func normalize(_ location: CGPoint) -> CGPoint? {
        guard contentFrameCG.width > 1, contentFrameCG.height > 1 else { return nil }
        let x = (location.x - contentFrameCG.minX) / contentFrameCG.width
        let y = (location.y - contentFrameCG.minY) / contentFrameCG.height
        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
        return CGPoint(x: x, y: y)
    }
}
