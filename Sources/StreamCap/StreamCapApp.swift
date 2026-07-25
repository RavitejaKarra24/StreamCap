import AppKit
import SwiftUI

@main
struct StreamCapApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        Window("StreamCap", id: "main") {
            ContentView()
                .environmentObject(appState)
                .frame(minWidth: 420, idealWidth: 460, minHeight: 640, idealHeight: 720)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 460, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
