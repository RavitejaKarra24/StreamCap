import AppKit
import SwiftUI

@main
struct StreamCapApp: App {
    @StateObject private var appState = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("StreamCap", id: "main") {
            ContentView()
                .environmentObject(appState)
                .frame(minWidth: 420, idealWidth: 460, minHeight: 640, idealHeight: 720)
                .onAppear { appDelegate.attach(appState: appState) }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 460, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Recording") {
                Button(recordCommandTitle) { appState.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!appState.canStartRecording && !appState.recordingState.isActive)
                Button(appState.recordingState == .paused ? "Resume" : "Pause") {
                    appState.togglePause()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(appState.recordingState != .recording && appState.recordingState != .paused)

                Divider()

                Button("Open Recordings Folder") { appState.openOutputFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Reveal Last Recording") { appState.revealLastOutput() }
                    .disabled(appState.lastOutputURL == nil)
            }
        }
    }

    private var recordCommandTitle: String {
        switch appState.recordingState {
        case .recording, .paused: return "Stop Recording"
        case .countingDown: return "Cancel Countdown"
        case .idle, .starting, .stopping, .failed: return "Start Recording"
        }
    }
}

/// Owns the menu bar item and makes sure an in-flight recording is finalized before
/// the process exits — an MP4 abandoned mid-write loses everything after the last
/// movie fragment.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?
    private weak var appState: AppState?
    private var isFinishingRecording = false

    @MainActor
    func attach(appState: AppState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        let controller = StatusItemController()
        controller.install(appState: appState)
        statusItem = controller
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the panel mid-recording must not throw away the recording; the menu
        // bar item keeps it reachable, and Dock/menu-bar clicks bring the panel back.
        false
    }

    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        appState?.activateControlPanel()
        return true
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState else { return .terminateNow }
        appState.savePreferences()

        // A second ⌘Q while the writer is finalizing must not be honoured: killing the
        // process mid-`finishWriting` is exactly the outcome this handler exists to
        // avoid. Cancel it and let the in-flight save reply when it is done.
        if isFinishingRecording {
            return .terminateCancel
        }

        // `.starting` and `.countingDown` count too — a recording that has opened the
        // writer but not yet reached `.recording` still has a file to close.
        guard appState.recordingState.isActive else {
            return .terminateNow
        }
        if case .countingDown = appState.recordingState {
            appState.cancelCountdown()
            return .terminateNow
        }
        isFinishingRecording = true
        Task { @MainActor in
            await appState.prepareForTermination()
            self.isFinishingRecording = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
