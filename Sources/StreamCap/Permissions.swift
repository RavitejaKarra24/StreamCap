import AVFoundation
import AppKit
import ScreenCaptureKit

enum PermissionKind: String, CaseIterable, Identifiable {
    case screen
    case camera
    case microphone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screen: return "Screen & System Audio"
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        }
    }

    var detail: String {
        switch self {
        case .screen:
            return "Required to capture the display and system sound."
        case .camera:
            return "Required for the streaming-style camera tile."
        case .microphone:
            return "Required so you can narrate over recordings."
        }
    }
}

@MainActor
final class PermissionMonitor: ObservableObject {
    @Published private(set) var screenGranted = false
    @Published private(set) var cameraGranted = false
    @Published private(set) var microphoneGranted = false

    func refresh() async {
        screenGranted = await Self.screenCaptureAllowed()
        cameraGranted = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func request(_ kind: PermissionKind) async {
        switch kind {
        case .screen:
            screenGranted = await Self.screenCaptureAllowed()
        case .camera:
            cameraGranted = await AVCaptureDevice.requestAccess(for: .video)
        case .microphone:
            microphoneGranted = await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    func openSystemSettings(for kind: PermissionKind) {
        let urlString: String
        switch kind {
        case .screen:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .camera:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        case .microphone:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        }
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Listing shareable content succeeds only when screen recording is allowed, and
    /// the first attempt is what shows the system prompt — so this both checks and
    /// requests.
    private static func screenCaptureAllowed() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return true
        } catch {
            return false
        }
    }
}
