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

    var id: String { rawValue }
}

enum RecordingState: Equatable {
    case idle
    case starting
    case recording
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .starting, .recording, .stopping:
            return true
        default:
            return false
        }
    }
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
