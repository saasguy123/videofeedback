import AppKit
import Carbon
import Foundation

/// Sendable trampoline used by the Carbon C callback to notify MainActor safely.
private final class HotKeyCallbackBox: @unchecked Sendable {
    let onTrigger: @Sendable (UInt32) -> Void

    init(onTrigger: @escaping @Sendable (UInt32) -> Void) {
        self.onTrigger = onTrigger
    }
}

/// Global keyboard shortcut manager powered by Carbon `RegisterEventHotKey`.
/// Works system-wide without requiring macOS Accessibility permissions.
/// Supports both the user's primary toggle shortcut (ID 1) and a temporary
/// Escape cancel shortcut during countdown (ID 2).
@MainActor
final class GlobalHotKeyManager {
    nonisolated private static let signature: OSType = 0x5646_484B // 'VFHK'
    nonisolated private static let primaryHotKeyID: UInt32 = 1
    nonisolated private static let escapeHotKeyID: UInt32 = 2

    private var eventHandlerRef: EventHandlerRef?
    private var primaryHotKeyRef: EventHotKeyRef?
    private var escapeHotKeyRef: EventHotKeyRef?
    private var callbackBox: HotKeyCallbackBox?

    private var primaryHandler: (@MainActor () -> Void)?
    private var escapeHandler: (@MainActor () -> Void)?

    private(set) var registeredKeyCode: UInt32 = 15
    private(set) var registeredModifiers: UInt32 = UInt32(cmdKey | optionKey)

    /// Registers (or re-registers) the primary global hotkey with Carbon.
    /// Default is `⌥⌘R` (`keyCode: 15`, `modifiers: cmdKey | optionKey`).
    @discardableResult
    func register(
        keyCode: UInt32,
        modifiers: UInt32,
        onTrigger: @escaping @MainActor () -> Void
    ) -> Bool {
        unregisterPrimary()

        self.primaryHandler = onTrigger
        self.registeredKeyCode = keyCode
        self.registeredModifiers = modifiers

        guard ensureEventHandlerInstalled() else {
            return false
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: Self.primaryHotKeyID
        )
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &primaryHotKeyRef
        )
        if status != noErr {
            primaryHotKeyRef = nil
            return false
        }
        return true
    }

    /// Temporarily registers global `Esc` (`kVK_Escape`, no modifiers) without requiring
    /// Accessibility permissions or disturbing the primary shortcut (used during countdown).
    @discardableResult
    func registerEscapeCancelHandler(
        onTrigger: @escaping @MainActor () -> Void
    ) -> Bool {
        unregisterEscapeCancelHandler()
        self.escapeHandler = onTrigger

        guard ensureEventHandlerInstalled() else {
            return false
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: Self.escapeHotKeyID
        )
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &escapeHotKeyRef
        )
        if status != noErr {
            escapeHotKeyRef = nil
            escapeHandler = nil
            return false
        }
        return true
    }

    func unregisterEscapeCancelHandler() {
        if let escapeHotKeyRef {
            UnregisterEventHotKey(escapeHotKeyRef)
            self.escapeHotKeyRef = nil
        }
        escapeHandler = nil
    }

    func unregisterPrimary() {
        if let primaryHotKeyRef {
            UnregisterEventHotKey(primaryHotKeyRef)
            self.primaryHotKeyRef = nil
        }
        primaryHandler = nil
    }

    func unregister() {
        unregisterPrimary()
        unregisterEscapeCancelHandler()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        callbackBox = nil
    }

    private func ensureEventHandlerInstalled() -> Bool {
        if eventHandlerRef != nil {
            return true
        }

        let box = HotKeyCallbackBox { [weak self] triggeredID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch triggeredID {
                case Self.primaryHotKeyID:
                    self.primaryHandler?()
                case Self.escapeHotKeyID:
                    self.escapeHandler?()
                default:
                    break
                }
            }
        }
        self.callbackBox = box

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            guard hotKeyID.id == GlobalHotKeyManager.primaryHotKeyID
                    || hotKeyID.id == GlobalHotKeyManager.escapeHotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            let box = Unmanaged<HotKeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            box.onTrigger(hotKeyID.id)
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            Unmanaged.passUnretained(box).toOpaque(),
            &eventHandlerRef
        )
        if installStatus != noErr {
            eventHandlerRef = nil
            callbackBox = nil
            return false
        }
        return true
    }
}

/// Converts between Carbon hotkey codes/modifiers, AppKit NSEvent flags, and macOS display glyphs.
enum ShortcutFormatter {
    static let defaultKeyCode: UInt32 = 15 // kVK_ANSI_R
    static let defaultModifiers: UInt32 = UInt32(cmdKey | optionKey) // 2304 (⌥⌘R)

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    static func format(keyCode: UInt32, modifiers: UInt32) -> String {
        var parts = ""
        if (modifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += keyLabel(for: keyCode)
        return parts
    }

    static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key\(keyCode)"
        }
    }
}
