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

/// Where the camera tile sits. `floating` is the draggable bubble; the rest pin it to
/// a corner of whatever is being recorded and recompute on every size change, so the
/// tile stays put when the target or the tile size changes.
enum CameraLayout: String, CaseIterable, Identifiable, Sendable {
    case floating = "Floating"
    case bottomRight = "Bottom right"
    case bottomLeft = "Bottom left"
    case topRight = "Top right"
    case topLeft = "Top left"

    var id: String { rawValue }

    var isPinned: Bool { self != .floating }

    var symbolName: String {
        switch self {
        case .floating: return "hand.draw"
        case .bottomRight: return "arrow.down.right.square"
        case .bottomLeft: return "arrow.down.left.square"
        case .topRight: return "arrow.up.right.square"
        case .topLeft: return "arrow.up.left.square"
        }
    }

    /// Tile origin in AppKit points. `content` is the recorded area's frame in that
    /// same space, so a pinned tile lands inside the video rather than inside the
    /// display when a region or window is the target.
    func origin(for size: CGSize, in content: CGRect, inset: CGFloat = 24) -> CGPoint? {
        // Inset shrinks on a small target so the tile is never pushed outside it.
        let usable = min(inset, max(0, min(content.width - size.width, content.height - size.height) / 2))
        switch self {
        case .floating:
            return nil
        case .bottomLeft:
            return CGPoint(x: content.minX + usable, y: content.minY + usable)
        case .bottomRight:
            return CGPoint(x: content.maxX - size.width - usable, y: content.minY + usable)
        case .topLeft:
            return CGPoint(x: content.minX + usable, y: content.maxY - size.height - usable)
        case .topRight:
            return CGPoint(x: content.maxX - size.width - usable, y: content.maxY - size.height - usable)
        }
    }
}

/// What the recorder points at: a whole display, one window on its own, or a
/// rectangle drawn on a display.
enum CaptureTargetKind: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "Window"
    case region = "Region"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .display: return "Everything on one screen"
        case .window: return "One window, even when covered"
        case .region: return "A rectangle you draw on one screen"
        }
    }
}

/// A user-drawn rectangle on one display.
///
/// Held in AppKit's global point space (bottom-left origin) because `NSScreen.frame`
/// and the camera tile's `NSWindow.frame` both live there — keeping the region in the
/// same space means the compositor needs no conversion to place the tile against it.
/// `sourceRect(displayAppKitFrame:)` converts to the display-local, top-left space
/// that `SCStreamConfiguration.sourceRect` expects.
struct CaptureRegion: Equatable, Sendable {
    var displayID: CGDirectDisplayID
    /// Global AppKit points, bottom-left origin.
    var appKitFrame: CGRect

    /// Below this a drag is a stray click rather than a region worth recording.
    static let minimumEdge: CGFloat = 32

    var isUsable: Bool {
        appKitFrame.width >= Self.minimumEdge && appKitFrame.height >= Self.minimumEdge
    }

    /// The rect ScreenCaptureKit wants: points, relative to the display's top-left
    /// corner. `displayAppKitFrame` is that same display's `NSScreen.frame`.
    func sourceRect(displayAppKitFrame: CGRect) -> CGRect {
        CGRect(
            x: appKitFrame.minX - displayAppKitFrame.minX,
            y: displayAppKitFrame.maxY - appKitFrame.maxY,
            width: appKitFrame.width,
            height: appKitFrame.height
        )
    }

    /// Region size in backing pixels, which is what the encoder is sized against.
    func pixelSize(scale: CGFloat) -> (width: Int, height: Int) {
        let s = max(scale, 1)
        return (
            max(Int((appKitFrame.width * s).rounded()), 2),
            max(Int((appKitFrame.height * s).rounded()), 2)
        )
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
    case uhd = "2160p"
    case ultra = "1440p"
    case high = "1080p"
    case medium = "720p"
    case low = "540p"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .native: return "Full display pixels"
        case .uhd: return "Max 3840 on long edge"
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
        case .uhd: return 3840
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

extension NSScreen {
    /// The `CGDirectDisplayID` this screen represents, which is how ScreenCaptureKit,
    /// `NSScreen`, and the saved display preference all refer to the same monitor.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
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
