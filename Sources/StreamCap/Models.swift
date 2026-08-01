import AppKit
import Foundation
import ScreenCaptureKit

enum CaptureMode: String, CaseIterable, Identifiable {
    case screenOnly = "Screen"
    case streaming = "Stream + Cam"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .screenOnly:
            return "Mac screen + adjustable audio"
        case .streaming:
            return "Screen with a movable camera tile"
        }
    }
}

enum CameraShape: String, CaseIterable, Identifiable, Sendable {
    case circle = "Circle"
    case rounded = "Rounded"
    case square = "Square"
    /// Keeps the camera's native aspect ratio (e.g. 16:9).
    case rectangle = "Rectangle"

    var id: String { rawValue }

    var isSquareBounds: Bool {
        self != .rectangle
    }
}

/// What the recorder points at: a whole display, or one window on its own.
enum CaptureTargetKind: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "Window"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .display: return "Everything on one screen"
        case .window: return "One window, even when covered"
        }
    }
}

/// Video codec written into the MP4.
enum VideoCodecOption: String, CaseIterable, Identifiable, Sendable {
    case h264 = "H.264"
    case hevc = "HEVC"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .h264: return "Plays everywhere, including older software"
        case .hevc: return "Roughly half the file size, needs macOS/iOS or a recent player"
        }
    }

    /// HEVC reaches comparable quality at a much lower bitrate.
    var bitsPerPixel: Double {
        switch self {
        case .h264: return 6
        case .hevc: return 3.2
        }
    }
}

/// Output resolution for screen capture (source is always scaled from the display).
enum CaptureQuality: String, CaseIterable, Identifiable, Sendable {
    case native = "Native"
    case ultra = "1440p"
    case high = "1080p"
    case medium = "720p"
    case low = "540p"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .native: return "Full display pixels"
        case .ultra: return "Max 2560 on long edge"
        case .high: return "Recommended balance of quality and CPU use"
        case .medium: return "Max 1280 on long edge"
        case .low: return "Max 960 on long edge"
        }
    }

    /// Long-edge pixel cap. `nil` = use native display pixels.
    var maxLongEdge: Int? {
        switch self {
        case .native: return nil
        case .ultra: return 2560
        case .high: return 1920
        case .medium: return 1280
        case .low: return 960
        }
    }

    /// Scale native pixel size down so the long edge ≤ cap (even dimensions for H.264).
    func outputSize(nativeWidth: Int, nativeHeight: Int) -> (width: Int, height: Int) {
        let nw = max(nativeWidth, 2)
        let nh = max(nativeHeight, 2)
        guard let cap = maxLongEdge else {
            return (even(nw), even(nh))
        }
        let longEdge = max(nw, nh)
        if longEdge <= cap {
            return (even(nw), even(nh))
        }
        let scale = Double(cap) / Double(longEdge)
        return (
            even(Int((Double(nw) * scale).rounded())),
            even(Int((Double(nh) * scale).rounded()))
        )
    }

    private func even(_ v: Int) -> Int {
        let x = max(v, 2)
        return x - (x % 2)
    }
}

enum RecordingState: Equatable {
    case idle
    case countingDown(Int)
    case starting
    case recording
    case paused
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .countingDown, .starting, .recording, .paused, .stopping:
            return true
        case .idle, .failed:
            return false
        }
    }

    var isCapturing: Bool {
        switch self {
        case .recording, .paused, .stopping:
            return true
        case .idle, .countingDown, .starting, .failed:
            return false
        }
    }
}

enum CountdownDuration: Int, CaseIterable, Identifiable {
    case off = 0
    case threeSeconds = 3
    case fiveSeconds = 5

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .threeSeconds: return "3 seconds"
        case .fiveSeconds: return "5 seconds"
        }
    }
}

enum AudioMeterSource: Sendable {
    case system
    case microphone
    case preflightMicrophone
}

struct AudioLevelSample: Equatable, Sendable {
    var rms: Float
    var peak: Float

    static let silent = AudioLevelSample(rms: 0, peak: 0)

    func applying(gain: Double) -> AudioLevelSample {
        let multiplier = Float(max(gain, 0))
        return AudioLevelSample(
            rms: min(rms * multiplier, 1),
            peak: min(peak * multiplier, 1)
        )
    }
}

enum AudioSignalHealth: Equatable {
    case inactive
    case listening
    case healthy
    case silent
    case clipping
    case unavailable
}

struct DisplayChoice: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
    let scDisplay: SCDisplay
    /// Display bounds in AppKit's global, bottom-left-origin point space. The camera
    /// tile's `NSWindow.frame` lives in that same space, so compositing the tile onto a
    /// secondary display needs this rather than `SCDisplay.frame` (top-left CG space).
    let appKitFrame: CGRect

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: DisplayChoice, rhs: DisplayChoice) -> Bool {
        lhs.id == rhs.id
    }
}

struct WindowChoice: Identifiable, Hashable {
    let id: CGWindowID
    /// Window title, or the app name when the window is untitled.
    let title: String
    let appName: String
    let width: Int
    let height: Int
    let scWindow: SCWindow
    /// Window bounds in AppKit's global, bottom-left-origin point space.
    let appKitFrame: CGRect

    var displayName: String {
        title.isEmpty ? appName : "\(appName) — \(title)"
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: WindowChoice, rhs: WindowChoice) -> Bool {
        lhs.id == rhs.id
    }
}

struct CameraChoice: Identifiable, Hashable {
    let id: String
    let name: String
}

struct MicChoice: Identifiable, Hashable {
    let id: String
    let name: String
}

/// ScreenCaptureKit reports frames in Core Graphics' global space (origin at the
/// top-left of the primary display, y growing downward). `NSWindow.frame` and
/// `CIImage` both use AppKit's space (origin bottom-left, y growing upward).
/// Mixing the two silently misplaces the composited camera tile on any layout
/// where the primary display is not the one being recorded.
enum CoordinateSpace {
    @MainActor
    static func appKitFrame(fromCoreGraphics frame: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return frame }
        return CGRect(
            x: frame.origin.x,
            y: primary.frame.height - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }
}

extension TimeInterval {
    /// `05:12` under an hour, `1:05:12` beyond it.
    var recordingClockString: String {
        let total = Int(max(self, 0).rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
