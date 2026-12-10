import AppKit
import Combine

/// Menu bar presence so a recording can be watched and stopped without hunting for the
/// control panel — which is normally hidden behind whatever is being recorded.
@MainActor
final class StatusItemController {
    private var statusItem: NSStatusItem?
    private weak var appState: AppState?
    private var cancellables = Set<AnyCancellable>()
    /// What is currently shown, so a refresh that changes nothing touches no AppKit.
    private var shown: Appearance?

    /// Everything the menu bar item displays.
    private struct Appearance: Equatable {
        var buttonTitle = ""
        var symbol = "record.circle"
        var symbolDescription = "StreamCap"
        var status = ""
        var recordTitle = ""
        var recordEnabled = false
        var pauseTitle = ""
        var pauseEnabled = false
        var revealEnabled = false
    }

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
        // Only `elapsed` is watched there: the audio meters change several times a
        // second and nothing here shows them.
        appState.telemetry.$elapsed
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        appState.objectWillChange
            .receive(on: DispatchQueue.main)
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
        let next = appearance(of: appState)
        guard next != shown else { return }

        if next.symbol != shown?.symbol {
            button.image = NSImage(systemSymbolName: next.symbol, accessibilityDescription: next.symbolDescription)
        }
        button.title = next.buttonTitle
        statusLabel.title = next.status
        recordItem.title = next.recordTitle
        recordItem.isEnabled = next.recordEnabled
        pauseItem.title = next.pauseTitle
        pauseItem.isEnabled = next.pauseEnabled
        revealItem.isEnabled = next.revealEnabled
        shown = next
    }

    private func appearance(of appState: AppState) -> Appearance {
        var look = Appearance()
        let clock = appState.telemetry.elapsed.recordingClockString

        switch appState.recordingState {
        case .recording:
            look.buttonTitle = " \(clock)"
            look.symbol = "record.circle.fill"
            look.symbolDescription = "Recording"
            look.status = "Recording · \(clock)"
        case .paused:
            look.buttonTitle = " \(clock)"
            look.symbol = "pause.circle.fill"
            look.symbolDescription = "Paused"
            look.status = "Paused · \(clock)"
        case .countingDown(let remaining):
            look.buttonTitle = " \(remaining)"
            look.symbol = "timer"
            look.symbolDescription = "Starting"
            look.status = "Starting in \(remaining)…"
        case .starting, .stopping:
            look.symbol = "hourglass"
            look.symbolDescription = "Working"
            look.status = appState.recordingState == .starting ? "Starting…" : "Saving…"
        case .idle, .failed:
            look.status = appState.canStartRecording ? "Ready" : "Setup needed"
        }

        // Only append a shortcut the OS actually granted; a hint for a combination
        // another app owns is worse than no hint.
        func withShortcut(_ text: String, for action: GlobalHotKeyCenter.Action) -> String {
            appState.hotKeyLabel(for: action).map { "\(text)  (\($0))" } ?? text
        }
        let recordText: String
        switch appState.recordingState {
        case .recording, .paused:
            recordText = "Stop Recording"
            look.recordEnabled = true
        case .countingDown:
            recordText = "Cancel Countdown"
            look.recordEnabled = true
        case .starting, .stopping:
            recordText = "Start Recording"
            look.recordEnabled = false
        case .idle, .failed:
            recordText = "Start Recording"
            look.recordEnabled = appState.canStartRecording
        }
        look.recordTitle = withShortcut(recordText, for: .toggleRecording)

        let isLive = appState.recordingState == .recording || appState.recordingState == .paused
        look.pauseTitle = withShortcut(appState.recordingState == .paused ? "Resume" : "Pause", for: .togglePause)
        look.pauseEnabled = isLive
        look.revealEnabled = appState.lastOutputURL != nil
        return look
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
