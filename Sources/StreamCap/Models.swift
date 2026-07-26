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

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: DisplayChoice, rhs: DisplayChoice) -> Bool {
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
