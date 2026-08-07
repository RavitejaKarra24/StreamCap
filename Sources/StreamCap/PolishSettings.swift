import AppKit
import CoreImage
import Foundation

/// What the post-recording pass should do. Everything here is a render decision, so a
/// change means re-rendering — never re-recording.
struct PolishSettings: Equatable, Sendable {
    var autoZoom: Bool
    var zoomStrength: Double
    var clickHighlights: Bool
    var motionBlur: Bool
    var background: PolishBackground
    /// Fraction of the shorter edge left as margin around the screen content.
    /// 0 disables padding, and with it the shadow and corner rounding that only make
    /// sense against a visible background.
    var padding: Double
    var cornerRadius: Double
    var shadow: Bool
    var deviceFrame: Bool
    /// Playback rate. 1 is untouched; 2 makes a 60-second recording 30 seconds.
    var speed: Double
    /// Trim, in seconds from the start of the source. `nil` means "no trim".
    var trimStart: Double?
    var trimEnd: Double?

    static let disabled = PolishSettings(
        autoZoom: false,
        zoomStrength: ZoomPlan.defaultScale,
        clickHighlights: false,
        motionBlur: false,
        background: .none,
        padding: 0,
        cornerRadius: 0,
        shadow: false,
        deviceFrame: false,
        speed: 1,
        trimStart: nil,
        trimEnd: nil
    )

    /// The default "make it look edited" preset behind the single checkbox.
    static let cinematic = PolishSettings(
        autoZoom: true,
        zoomStrength: ZoomPlan.defaultScale,
        clickHighlights: true,
        motionBlur: true,
        background: .gradientBlue,
        padding: 0.05,
        cornerRadius: 14,
        shadow: true,
        deviceFrame: false,
        speed: 1,
        trimStart: nil,
        trimEnd: nil
    )

    /// Whether anything here would actually change a frame. A render that would be a
    /// straight copy is not worth the time or the disk space.
    var changesVideo: Bool {
        autoZoom || clickHighlights || motionBlur || padding > 0.001
            || background != .none || deviceFrame
    }

    var changesTiming: Bool {
        abs(speed - 1) > 0.001 || trimStart != nil || trimEnd != nil
    }

    var isNoOp: Bool { !changesVideo && !changesTiming }
}

/// What sits behind the screen recording once padding pulls it away from the edges.
enum PolishBackground: String, CaseIterable, Identifiable, Equatable, Sendable {
    case none = "None"
    case charcoal = "Charcoal"
    case gradientBlue = "Ocean"
    case gradientWarm = "Sunset"
    case gradientViolet = "Violet"

    var id: String { rawValue }

    var isGradient: Bool {
        switch self {
        case .none, .charcoal: return false
        case .gradientBlue, .gradientWarm, .gradientViolet: return true
        }
    }

    /// Start and end colours of the gradient, or a flat pair for a solid fill.
    var colors: (CIColor, CIColor)? {
        switch self {
        case .none:
            return nil
        case .charcoal:
            return (CIColor(red: 0.10, green: 0.11, blue: 0.13), CIColor(red: 0.10, green: 0.11, blue: 0.13))
        case .gradientBlue:
            return (CIColor(red: 0.05, green: 0.24, blue: 0.45), CIColor(red: 0.10, green: 0.52, blue: 0.62))
        case .gradientWarm:
            return (CIColor(red: 0.55, green: 0.19, blue: 0.25), CIColor(red: 0.85, green: 0.47, blue: 0.24))
        case .gradientViolet:
            return (CIColor(red: 0.23, green: 0.13, blue: 0.42), CIColor(red: 0.51, green: 0.24, blue: 0.60))
        }
    }
}
