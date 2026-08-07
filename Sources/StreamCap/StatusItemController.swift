import AppKit
import Combine

/// Menu bar presence so a recording can be watched and stopped without hunting for the
/// control panel — which is normally hidden behind whatever is being recorded.
@MainActor
final class StatusItemController {
    private var statusItem: NSStatusItem?
    private weak var appState: AppState?
    private var cancellables = Set<AnyCancellable>()

    private let recordItem = NSMenuItem(title: "Start Recording", action: nil, keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "Pause", action: nil, keyEquivalent: "")
    private let statusLabel = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
    private let revealItem = NSMenuItem(title: "Reveal Last Recording", action: nil, keyEquivalent: "")

    func install(appState: AppState) {
        self.appState = appState

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "record.circle",
            accessibilityDescription: "StreamCap"
        )
        item.button?.imagePosition = .imageLeading
        item.menu = makeMenu()
        statusItem = item

        // The elapsed time lives on telemetry, the rest on AppState; both drive the title.
        appState.telemetry.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        appState.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        refresh()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        statusLabel.isEnabled = false
        menu.addItem(statusLabel)
        menu.addItem(.separator())

        recordItem.target = self
        recordItem.action = #selector(toggleRecording)
        menu.addItem(recordItem)

        pauseItem.target = self
        pauseItem.action = #selector(togglePause)
        menu.addItem(pauseItem)

        menu.addItem(.separator())

        let showItem = NSMenuItem(title: "Show StreamCap", action: #selector(showControlPanel), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        revealItem.target = self
        revealItem.action = #selector(revealLast)
        menu.addItem(revealItem)

        let folderItem = NSMenuItem(title: "Open Recordings Folder", action: #selector(openFolder), keyEquivalent: "")
        folderItem.target = self
        menu.addItem(folderItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit StreamCap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        return menu
    }

    private func refresh() {
        guard let appState, let button = statusItem?.button else { return }

        switch appState.recordingState {
        case .recording:
            button.title = " \(appState.telemetry.elapsed.recordingClockString)"
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            statusLabel.title = "Recording · \(appState.telemetry.elapsed.recordingClockString)"
        case .paused:
            button.title = " \(appState.telemetry.elapsed.recordingClockString)"
            button.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Paused")
            statusLabel.title = "Paused · \(appState.telemetry.elapsed.recordingClockString)"
        case .countingDown(let remaining):
            button.title = " \(remaining)"
            button.image = NSImage(systemSymbolName: "timer", accessibilityDescription: "Starting")
            statusLabel.title = "Starting in \(remaining)…"
        case .starting, .stopping:
            button.title = ""
            button.image = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Working")
            statusLabel.title = appState.recordingState == .starting ? "Starting…" : "Saving…"
        case .idle, .failed:
            button.title = ""
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "StreamCap")
            statusLabel.title = appState.canStartRecording ? "Ready" : "Setup needed"
        }

        // Only append a shortcut the OS actually granted; a hint for a combination
        // another app owns is worse than no hint.
        let recordKey = appState.hotKeyLabel(for: .toggleRecording)
        func recordTitle(_ text: String) -> String {
            recordKey.map { "\(text)  (\($0))" } ?? text
        }
        switch appState.recordingState {
        case .recording, .paused:
            recordItem.title = recordTitle("Stop Recording")
            recordItem.isEnabled = true
        case .countingDown:
            recordItem.title = recordTitle("Cancel Countdown")
            recordItem.isEnabled = true
        case .starting, .stopping:
            recordItem.title = recordTitle("Start Recording")
            recordItem.isEnabled = false
        case .idle, .failed:
            recordItem.title = recordTitle("Start Recording")
            recordItem.isEnabled = appState.canStartRecording
        }

        let pauseText = appState.recordingState == .paused ? "Resume" : "Pause"
        pauseItem.title = appState.hotKeyLabel(for: .togglePause)
            .map { "\(pauseText)  (\($0))" } ?? pauseText
        pauseItem.isEnabled = appState.recordingState == .recording || appState.recordingState == .paused
        revealItem.isEnabled = appState.lastOutputURL != nil
    }

    @objc private func toggleRecording() {
        appState?.toggleRecording()
    }

    @objc private func togglePause() {
        appState?.togglePause()
    }

    @objc private func showControlPanel() {
        appState?.activateControlPanel()
    }

    @objc private func revealLast() {
        appState?.revealLastOutput()
    }

    @objc private func openFolder() {
        appState?.openOutputFolder()
    }
}
