import AppKit
import Carbon.HIToolbox

/// Process-wide shortcuts that fire even when another app is frontmost.
///
/// Carbon's `RegisterEventHotKey` is used rather than an `NSEvent` global monitor
/// because the Carbon API needs no Accessibility permission — StreamCap already asks
/// for three privacy grants, and a fourth just to stop a recording is a poor trade.
/// A key plus its modifiers, in the Carbon terms `RegisterEventHotKey` wants.
struct HotKeyBinding: Equatable, Sendable {
    var keyCode: UInt32
    /// Carbon modifier mask: `controlKey`, `cmdKey`, `optionKey`, `shiftKey`.
    var modifiers: UInt32

    /// A shortcut with no command or control key would swallow ordinary typing in
    /// every app, since Carbon hot keys are process-wide.
    var isValid: Bool {
        modifiers & UInt32(cmdKey | controlKey) != 0 && Self.keyLabels[keyCode] != nil
    }

    var displayName: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + (Self.keyLabels[keyCode] ?? "?")
    }

    // MARK: Persistence

    /// Stored as `modifiers:keyCode` — two integers, so no decoding can go wrong in a
    /// way that produces a *different valid* shortcut.
    var storageString: String { "\(modifiers):\(keyCode)" }

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init?(storageString: String) {
        let parts = storageString.split(separator: ":")
        guard parts.count == 2,
              let modifiers = UInt32(parts[0]),
              let keyCode = UInt32(parts[1])
        else { return nil }
        self.init(keyCode: keyCode, modifiers: modifiers)
        guard isValid else { return nil }
    }

    /// Builds a binding from a captured key press, or `nil` if it is not bindable.
    static func from(event: NSEvent) -> HotKeyBinding? {
        var carbon: UInt32 = 0
        if event.modifierFlags.contains(.control) { carbon |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { carbon |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { carbon |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.command) { carbon |= UInt32(cmdKey) }
        let binding = HotKeyBinding(keyCode: UInt32(event.keyCode), modifiers: carbon)
        return binding.isValid ? binding : nil
    }

    /// Virtual key codes are layout-independent, so the label has to come from a
    /// table rather than from whatever character the current layout produces.
    /// Restricted to keys that make sensible global shortcuts.
    static let keyLabels: [UInt32: String] = {
        var labels: [UInt32: String] = [
            UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
            UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
            UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
            UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
            UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
            UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
            UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
            UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
            UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
            UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
            UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
            UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
            UInt32(kVK_ANSI_9): "9",
            UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥",
            UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
            UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
            UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Semicolon): ";",
            UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Comma): ",",
            UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
            UInt32(kVK_ANSI_Grave): "`",
            UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
            UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        ]
        let functionKeys: [Int] = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        ]
        for (index, code) in functionKeys.enumerated() {
            labels[UInt32(code)] = "F\(index + 1)"
        }
        return labels
    }()
}

@MainActor
final class GlobalHotKeyCenter {
    enum Action: UInt32, CaseIterable, Identifiable {
        case toggleRecording = 1
        case togglePause = 2

        var id: UInt32 { rawValue }

        var title: String {
            switch self {
            case .toggleRecording: return "Start / stop recording"
            case .togglePause: return "Pause / resume"
            }
        }

        /// ⌃⌘ — chosen because ⌘⇧R and friends are widely taken by browsers and editors.
        var defaultBinding: HotKeyBinding {
            switch self {
            case .toggleRecording:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | cmdKey))
            case .togglePause:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | cmdKey))
            }
        }
    }

    static let shared = GlobalHotKeyCenter()

    private var handlers: [Action: () -> Void] = [:]
    private var hotKeyRefs: [Action: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    /// Which actions the OS actually gave us, so the UI can say which one is taken
    /// rather than hiding every hint the moment one fails.
    private(set) var activeBindings: [Action: HotKeyBinding] = [:]

    private init() {}

    /// Installs every shortcut. Returns `false` when the OS refuses a registration —
    /// usually because another app already owns the combination.
    @discardableResult
    func register(
        bindings: [Action: HotKeyBinding],
        handler: @escaping (Action) -> Void
    ) -> Bool {
        unregister()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventCallback,
            1,
            &eventType,
            selfPointer,
            &eventHandler
        )
        guard installStatus == noErr else {
            NSLog("StreamCap: hot key handler install failed (%d)", installStatus)
            return false
        }

        var allRegistered = true
        for action in Action.allCases {
            let binding = bindings[action] ?? action.defaultBinding
            handlers[action] = { handler(action) }
            var reference: EventHotKeyRef?
            let identifier = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let status = RegisterEventHotKey(
                binding.keyCode,
                binding.modifiers,
                identifier,
                GetApplicationEventTarget(),
                0,
                &reference
            )
            if status == noErr, let reference {
                hotKeyRefs[action] = reference
                activeBindings[action] = binding
            } else {
                allRegistered = false
                NSLog("StreamCap: could not register hot key %@ (%d)", binding.displayName, status)
            }
        }
        return allRegistered
    }

    func unregister() {
        for reference in hotKeyRefs.values {
            UnregisterEventHotKey(reference)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        activeBindings.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    fileprivate func perform(id: UInt32) -> Bool {
        guard let action = Action(rawValue: id), let handler = handlers[action] else {
            return false
        }
        handler()
        return true
    }

    /// Four-character code identifying this app's hot keys to the Carbon event system.
    fileprivate nonisolated static let signature = OSType(0x5343_4150) // 'SCAP'
}

private func hotKeyEventCallback(
    _ handlerCallRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }

    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &identifier
    )
    guard status == noErr else { return status }
    guard identifier.signature == GlobalHotKeyCenter.signature else {
        return OSStatus(eventNotHandledErr)
    }

    let center = Unmanaged<GlobalHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
    let hotKeyID = identifier.id
    // Carbon delivers on the main thread, but hop explicitly so the isolation is checked.
    let handled = MainActor.assumeIsolated {
        center.perform(id: hotKeyID)
    }
    return handled ? noErr : OSStatus(eventNotHandledErr)
}
