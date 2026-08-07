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
    private var samples: [CursorTrackFile.Sample] = []
    private var clicks: [CursorTrackFile.Click] = []
    private var monitors: [Any] = []
    private var timer: DispatchSourceTimer?

    /// The recorded area in Core Graphics space (top-left origin), captured once at
    /// start so the sampling queue never has to touch `NSScreen`.
    private var contentFrameCG: CGRect = .zero
    private var contentPointSize: CGSize = .zero

    /// Same active-time bookkeeping the elapsed clock uses: paused spans are excluded
    /// so sidecar timestamps line up with the recorder's presentation timestamps,
    /// which have `accumulatedPauseDuration` subtracted out.
    private var segmentStartedAt: TimeInterval?
    private var elapsedBeforeSegment: TimeInterval = 0

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.streamcap.cursor-track")
    private let sampleInterval: TimeInterval = 1.0 / 60.0

    private(set) var isRunning = false

    /// Begins sampling. `contentFrame` is the recorded area in AppKit points.
    func start(contentFrame: CGRect) {
        stop()
        guard contentFrame.width > 1, contentFrame.height > 1 else { return }

        // AppKit is bottom-left origin; Core Graphics (which `CGEvent.location` uses)
        // is top-left, measured from the *primary* display. Converting once here means
        // the 60 Hz sampler does no coordinate work and touches no main-actor state.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? contentFrame.maxY
        contentFrameCG = CGRect(
            x: contentFrame.minX,
            y: primaryHeight - contentFrame.maxY,
            width: contentFrame.width,
            height: contentFrame.height
        )
        contentPointSize = contentFrame.size

        lock.lock()
        samples.removeAll()
        clicks.removeAll()
        lock.unlock()

        elapsedBeforeSegment = 0
        segmentStartedAt = ProcessInfo.processInfo.systemUptime
        isRunning = true

        installMonitors()
        startTimer()
    }

    func pause() {
        guard isRunning, let started = segmentStartedAt else { return }
        elapsedBeforeSegment += ProcessInfo.processInfo.systemUptime - started
        segmentStartedAt = nil
    }

    func resume() {
        guard isRunning, segmentStartedAt == nil else { return }
        segmentStartedAt = ProcessInfo.processInfo.systemUptime
    }

    /// Stops sampling and writes the sidecar next to `movieURL`.
    ///
    /// Returns the sidecar URL, or `nil` if nothing useful was captured or the write
    /// failed — a missing sidecar only means "no polish available", never a lost
    /// recording, so failures here are deliberately non-fatal.
    @discardableResult
    func finish(movieURL: URL) -> URL? {
        let duration = currentTime()
        stop()

        lock.lock()
        let capturedSamples = samples
        let capturedClicks = clicks
        lock.unlock()

        guard capturedSamples.count > 1, duration > 0.1 else { return nil }

        let file = CursorTrackFile(
            version: CursorTrackFile.currentVersion,
            contentWidth: Double(contentPointSize.width),
            contentHeight: Double(contentPointSize.height),
            duration: duration,
            samples: capturedSamples,
            clicks: capturedClicks
        )
        let url = CursorTrackFile.url(for: movieURL)
        do {
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
            return url
        } catch {
            NSLog("StreamCap: could not write cursor track: %@", error.localizedDescription)
            return nil
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
        isRunning = false
        segmentStartedAt = nil
    }

    // MARK: - Internals

    private func currentTime() -> TimeInterval {
        let active = segmentStartedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        return elapsedBeforeSegment + active
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now(), repeating: sampleInterval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // `CGEvent(source:)?.location` is thread-safe and needs no permission, so
            // the sampler stays entirely off the main thread. `NSEvent.mouseLocation`
            // would drag 60 main-thread wakeups a second into a recording session.
            guard let location = CGEvent(source: nil)?.location else { return }
            Task { @MainActor [weak self] in
                self?.record(location: location)
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func record(location: CGPoint) {
        // Paused: the clock is frozen, so a sample here would pile onto one timestamp.
        guard isRunning, segmentStartedAt != nil else { return }
        guard let point = normalize(location) else { return }
        let sample = CursorTrackFile.Sample(t: currentTime(), x: point.x, y: point.y)
        lock.lock()
        samples.append(sample)
        lock.unlock()
    }

    /// Converts a Core Graphics screen point into 0…1 within the recorded area.
    /// Returns `nil` when the pointer is outside it — off-target movement should not
    /// drag a zoom across the frame.
    private func normalize(_ location: CGPoint) -> CGPoint? {
        guard contentFrameCG.width > 1, contentFrameCG.height > 1 else { return nil }
        let x = (location.x - contentFrameCG.minX) / contentFrameCG.width
        let y = (location.y - contentFrameCG.minY) / contentFrameCG.height
        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        // Global monitors observe *other* apps, which is exactly right: a click inside
        // StreamCap's own control panel is not part of the demonstration.
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            Task { @MainActor [weak self] in
                self?.record(click: event)
            }
        })
        if let monitor {
            monitors.append(monitor)
        }
    }

    private func record(click event: NSEvent) {
        guard isRunning, segmentStartedAt != nil else { return }
        guard let location = CGEvent(source: nil)?.location,
              let point = normalize(location)
        else { return }

        let kind: CursorTrackFile.Click.Kind
        switch event.type {
        case .leftMouseDown: kind = .left
        case .rightMouseDown: kind = .right
        case .scrollWheel: kind = .scroll
        default: kind = .other
        }

        let click = CursorTrackFile.Click(t: currentTime(), x: point.x, y: point.y, kind: kind)
        lock.lock()
        // Scroll wheels fire continuously; one zoom trigger per burst is plenty.
        if kind == .scroll, let last = clicks.last, last.kind == .scroll, click.t - last.t < 0.5 {
            lock.unlock()
            return
        }
        clicks.append(click)
        lock.unlock()
    }
}
