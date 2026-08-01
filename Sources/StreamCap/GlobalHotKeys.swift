import AppKit
import Carbon.HIToolbox

/// Process-wide shortcuts that fire even when another app is frontmost.
///
/// Carbon's `RegisterEventHotKey` is used rather than an `NSEvent` global monitor
/// because the Carbon API needs no Accessibility permission — StreamCap already asks
/// for three privacy grants, and a fourth just to stop a recording is a poor trade.
@MainActor
final class GlobalHotKeyCenter {
    enum Action: UInt32, CaseIterable {
        case toggleRecording = 1
        case togglePause = 2

        var keyCode: UInt32 {
            switch self {
            case .toggleRecording: return UInt32(kVK_ANSI_R)
            case .togglePause: return UInt32(kVK_ANSI_P)
            }
        }

        /// ⌃⌘ — chosen because ⌘⇧R and friends are widely taken by browsers and editors.
        var modifiers: UInt32 {
            UInt32(controlKey | cmdKey)
        }

        var displayName: String {
            switch self {
            case .toggleRecording: return "⌃⌘R"
            case .togglePause: return "⌃⌘P"
            }
        }
    }

    static let shared = GlobalHotKeyCenter()

    private var handlers: [Action: () -> Void] = [:]
    private var hotKeyRefs: [Action: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private(set) var isRegistered = false

    private init() {}

    /// Installs every shortcut. Returns `false` when the OS refuses a registration —
    /// usually because another app already owns the combination.
    @discardableResult
    func register(handler: @escaping (Action) -> Void) -> Bool {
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
            handlers[action] = { handler(action) }
            var reference: EventHotKeyRef?
            let identifier = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let status = RegisterEventHotKey(
                action.keyCode,
                action.modifiers,
                identifier,
                GetApplicationEventTarget(),
                0,
                &reference
            )
            if status == noErr, let reference {
                hotKeyRefs[action] = reference
            } else {
                allRegistered = false
                NSLog("StreamCap: could not register hot key %@ (%d)", action.displayName, status)
            }
        }
        isRegistered = !hotKeyRefs.isEmpty
        return allRegistered
    }

    func unregister() {
        for reference in hotKeyRefs.values {
            UnregisterEventHotKey(reference)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
        isRegistered = false
    }

    fileprivate func perform(id: UInt32) {
        guard let action = Action(rawValue: id) else { return }
        handlers[action]?()
    }

    /// Four-character code identifying this app's hot keys to the Carbon event system.
    private static let signature = OSType(0x5343_4150) // 'SCAP'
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

    let center = Unmanaged<GlobalHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
    let hotKeyID = identifier.id
    // Carbon delivers on the main thread, but hop explicitly so the isolation is checked.
    MainActor.assumeIsolated {
        center.perform(id: hotKeyID)
    }
    return noErr
}
