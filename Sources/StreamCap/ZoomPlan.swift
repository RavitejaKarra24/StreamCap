import CoreGraphics
import Foundation

/// Turns a cursor track into a timeline of zoom rectangles.
///
/// This is the "smart" part of auto-zoom, and it is deliberately pure: given the same
/// clicks it produces the same plan, with no CoreImage, no files, and no clock. That
/// makes the interesting cases — overlapping clicks, a click near the frame edge,
/// clicks either side of a pause — checkable without recording anything.
struct ZoomPlan {
    /// One sustained zoom, already merged with any neighbours that overlapped it.
    struct Segment: Equatable {
        /// Seconds. The zoom eases in over `[start, start + rampIn]` and out over
        /// `[end - rampOut, end]`.
        var start: Double
        var end: Double
        var rampIn: Double
        var rampOut: Double
        /// Zoom centre in normalised content coordinates, top-left origin.
        var focus: CGPoint
        /// 1 = no zoom. 2 = half the frame fills the output.
        var scale: Double
    }

    var segments: [Segment]

    // MARK: Tuning

    /// How long a single click holds the zoom before easing back out.
    static let defaultHold: Double = 1.6
    static let defaultRamp: Double = 0.45
    static let defaultScale: Double = 1.6
    /// Clicks closer together than this are treated as one gesture (double-clicks,
    /// drag handles, a burst of typing-adjacent clicks) rather than two zooms.
    static let mergeWindow: Double = 1.2

    /// Builds a plan from a cursor track.
    ///
    /// - Parameters:
    ///   - clicks: click events, assumed sorted by time.
    ///   - duration: recording length, so a trailing zoom is trimmed to fit.
    static func build(
        clicks: [CursorTrackFile.Click],
        duration: Double,
        scale: Double = defaultScale,
        hold: Double = defaultHold,
        ramp: Double = defaultRamp
    ) -> ZoomPlan {
        guard duration > 0, !clicks.isEmpty, scale > 1.001 else {
            return ZoomPlan(segments: [])
        }

        var segments: [Segment] = []
        for click in clicks.sorted(by: { $0.t < $1.t }) {
            // Start easing *before* the click so the zoom has arrived by the time the
            // thing being clicked matters. This is the whole reason the effect cannot
            // be produced live: it needs to know the click is coming.
            let start = max(0, click.t - ramp)
            let end = min(duration, click.t + hold)
            guard end > start else { continue }
            let focus = CGPoint(
                x: min(max(click.x, 0), 1),
                y: min(max(click.y, 0), 1)
            )

            if var previous = segments.last, click.t - previous.end < mergeWindow || click.t < previous.end {
                // Extend the running zoom and drift its focus toward the new click,
                // rather than snapping out and back in — which reads as a glitch.
                previous.end = max(previous.end, end)
                previous.focus = CGPoint(
                    x: (previous.focus.x + focus.x) / 2,
                    y: (previous.focus.y + focus.y) / 2
                )
                segments[segments.count - 1] = previous
            } else {
                segments.append(Segment(
                    start: start,
                    end: end,
                    rampIn: ramp,
                    rampOut: ramp,
                    focus: focus,
                    scale: scale
                ))
            }
        }

        // A merged segment can outlast its ramps; clamp so a short one never ramps in
        // and out past its own midpoint (which would make the eased scale discontinuous).
        for index in segments.indices {
            let length = segments[index].end - segments[index].start
            let maximumRamp = max(0.05, length / 2)
            segments[index].rampIn = min(segments[index].rampIn, maximumRamp)
            segments[index].rampOut = min(segments[index].rampOut, maximumRamp)
        }

        return ZoomPlan(segments: segments)
    }

    /// The zoom state at a given time: the scale, and where to centre it.
    /// Scale 1 with a centred focus means "no zoom" and lets the renderer skip work.
    func state(at time: Double) -> (scale: Double, focus: CGPoint) {
        guard let segment = segments.first(where: { time >= $0.start && time <= $0.end }) else {
            return (1, CGPoint(x: 0.5, y: 0.5))
        }

        let easedProgress: Double
        if time < segment.start + segment.rampIn, segment.rampIn > 0 {
            easedProgress = Self.smoothstep((time - segment.start) / segment.rampIn)
        } else if time > segment.end - segment.rampOut, segment.rampOut > 0 {
            easedProgress = Self.smoothstep((segment.end - time) / segment.rampOut)
        } else {
            easedProgress = 1
        }

        let scale = 1 + (segment.scale - 1) * easedProgress
        return (scale, segment.focus)
    }

    /// Classic cubic ease. Zero slope at both ends, so a zoom never starts or stops
    /// with a visible jerk.
    static func smoothstep(_ value: Double) -> Double {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// The source rectangle to sample for a given zoom state, in normalised
    /// coordinates with a top-left origin.
    ///
    /// Clamped so the rectangle never leaves the frame: a click in a corner zooms as
    /// far as it can toward that corner and then stops, instead of sampling past the
    /// edge and rendering a band of empty pixels.
    static func sourceRect(scale: Double, focus: CGPoint) -> CGRect {
        guard scale > 1.001 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let size = 1 / scale
        let x = min(max(focus.x - size / 2, 0), 1 - size)
        let y = min(max(focus.y - size / 2, 0), 1 - size)
        return CGRect(x: x, y: y, width: size, height: size)
    }
}
