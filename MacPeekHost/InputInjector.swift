import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Injects low-latency mouse, pixel-smooth scroll, keyboard, and clipboard events
/// onto the host Mac using `CGEvent`.
enum InputInjector {
    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Returns `true` only when macOS reports the current session is on the lock screen.
    static var isScreenLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    /// Clears any held modifier flags so remote unlock typing can't be altered by stuck keys.
    static func clearModifiers() {
        modifierLock.lock()
        activeModifiers = []
        modifierLock.unlock()
    }

    /// Types the Mac unlock password directly via `CGEvent` keystrokes (never touches the clipboard)
    /// and presses Return. Caller must verify `isScreenLocked` immediately beforehand.
    static func typeUnlockPassword(_ passwordData: Data) {
        guard let text = String(data: passwordData, encoding: .utf8), !text.isEmpty else {
            return
        }
        clearModifiers()

        // Nudge the lock screen with a harmless Shift tap so the password field is ready if hidden.
        if let shiftDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Shift), keyDown: true),
           let shiftUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Shift), keyDown: false) {
            shiftDown.post(tap: .cghidEventTap)
            shiftUp.post(tap: .cghidEventTap)
        }
        usleep(150_000)

        for ch in text {
            guard let keysym = MacKeysym.forCharacter(ch) else { continue }
            keyEvent(keysym: keysym, down: true)
            usleep(6_000)
            keyEvent(keysym: keysym, down: false)
            usleep(12_000)
        }

        usleep(80_000)
        keyEvent(keysym: MacKeysym.returnKey, down: true)
        usleep(12_000)
        keyEvent(keysym: MacKeysym.returnKey, down: false)
    }

    static func promptAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func promptScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    private static var displayPointBounds: CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    static var currentNormalizedCursorPosition: (xNorm: Float, yNorm: Float)? {
        guard let loc = CGEvent(source: nil)?.location else { return nil }
        let bounds = displayPointBounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let x = Float(max(0, min(1, (loc.x - bounds.origin.x) / bounds.width)))
        let y = Float(max(0, min(1, (loc.y - bounds.origin.y) / bounds.height)))
        return (x, y)
    }

    private static func point(fromNormalized xNorm: Float, yNorm: Float) -> CGPoint {
        let bounds = displayPointBounds
        let x = bounds.origin.x + CGFloat(max(0, min(1, xNorm))) * bounds.width
        let y = bounds.origin.y + CGFloat(max(0, min(1, yNorm))) * bounds.height
        return CGPoint(x: x, y: y)
    }

    static func moveMouse(xNorm: Float, yNorm: Float, draggingButton: StreamMouseButton? = nil) {
        let pt = point(fromNormalized: xNorm, yNorm: yNorm)
        let eventType: CGEventType
        let button: CGMouseButton
        switch draggingButton {
        case .left:
            eventType = .leftMouseDragged
            button = .left
        case .right:
            eventType = .rightMouseDragged
            button = .right
        case .middle:
            eventType = .otherMouseDragged
            button = .center
        case .none:
            eventType = .mouseMoved
            button = .left
        }
        CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: pt, mouseButton: button)?
            .post(tap: .cghidEventTap)
    }

    static func mouseButton(button: StreamMouseButton, down: Bool, xNorm: Float, yNorm: Float, clickCount: Int64 = 1) {
        let pt = point(fromNormalized: xNorm, yNorm: yNorm)
        let (eventType, cgButton): (CGEventType, CGMouseButton) = {
            switch (button, down) {
            case (.left, true): return (.leftMouseDown, .left)
            case (.left, false): return (.leftMouseUp, .left)
            case (.right, true): return (.rightMouseDown, .right)
            case (.right, false): return (.rightMouseUp, .right)
            case (.middle, true): return (.otherMouseDown, .center)
            case (.middle, false): return (.otherMouseUp, .center)
            }
        }()

        if let event = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: pt, mouseButton: cgButton) {
            event.setIntegerValueField(.mouseEventClickState, value: clickCount)
            event.post(tap: .cghidEventTap)
        }
    }

    static func click(button: StreamMouseButton, count: Int, xNorm: Float, yNorm: Float) {
        let pt = point(fromNormalized: xNorm, yNorm: yNorm)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)

        for i in 1...max(1, count) {
            mouseButton(button: button, down: true, xNorm: xNorm, yNorm: yNorm, clickCount: Int64(i))
            usleep(12_000)
            mouseButton(button: button, down: false, xNorm: xNorm, yNorm: yNorm, clickCount: Int64(i))
            if i < count {
                usleep(20_000)
            }
        }
    }

    /// True smooth pixel-level scrolling matching a physical MacBook trackpad.
    static func scrollPixel(dx: Float, dy: Float, xNorm: Float, yNorm: Float) {
        let pt = point(fromNormalized: xNorm, yNorm: yNorm)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            _ = move
        }
        let wheelY = Int32(dy.rounded())
        let wheelX = Int32(dx.rounded())
        guard wheelX != 0 || wheelY != 0 else { return }

        if let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: wheelY,
            wheel2: wheelX,
            wheel3: 0
        ) {
            event.post(tap: .cghidEventTap)
        }
    }

    static func pasteClipboard(_ text: String, pasteAfter: Bool) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        if pasteAfter {
            let cmd = CGKeyCode(kVK_Command)
            let vKey = CGKeyCode(kVK_ANSI_V)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: vKey, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: vKey, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            _ = cmd
        }
    }

    // Track held modifier flags so combinations like ⌘Tab, ⌘Space, ⌘W, ⌘R work seamlessly.
    private static let modifierLock = NSLock()
    private static var activeModifiers: CGEventFlags = []

    static func keyEvent(keysym: UInt32, down: Bool) {
        if let modFlag = modifierFlag(for: keysym) {
            modifierLock.lock()
            if down {
                activeModifiers.insert(modFlag)
            } else {
                activeModifiers.remove(modFlag)
            }
            let keyCode = virtualKeyCode(for: keysym) ?? 0
            modifierLock.unlock()

            if let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) {
                modifierLock.lock()
                event.flags = activeModifiers
                modifierLock.unlock()
                event.post(tap: .cghidEventTap)
            }
            return
        }

        if let (keyCode, needsShift) = keyMapping(for: keysym) {
            modifierLock.lock()
            var flags = activeModifiers
            modifierLock.unlock()
            if needsShift {
                flags.insert(.maskShift)
            }
            if let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) {
                event.flags = flags
                event.post(tap: .cghidEventTap)
            }
            return
        }

        // Unicode fallback for non-ASCII characters (only emit on keyDown so characters don't double-type).
        guard down else { return }
        let scalarValue: UInt32?
        if (0x0100_0000...0x0110_FFFF).contains(keysym) {
            scalarValue = keysym & 0x00FF_FFFF
        } else if (0x20...0xFF).contains(keysym) {
            scalarValue = keysym
        } else {
            scalarValue = nil
        }

        if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
            var utf16 = Array(String(scalar).utf16)
            if let downEv = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let upEv = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                modifierLock.lock()
                let flags = activeModifiers
                modifierLock.unlock()
                downEv.flags = flags
                upEv.flags = flags
                downEv.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                upEv.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                downEv.post(tap: .cghidEventTap)
                upEv.post(tap: .cghidEventTap)
            }
        }
    }

    private static func modifierFlag(for keysym: UInt32) -> CGEventFlags? {
        switch keysym {
        case 0xFFE1, 0xFFE2: return .maskShift
        case 0xFFE3, 0xFFE4: return .maskControl
        case 0xFFE9, 0xFFEA: return .maskAlternate
        case 0xFFEB, 0xFFEC, 0xFFE7: return .maskCommand
        default: return nil
        }
    }

    private static func virtualKeyCode(for keysym: UInt32) -> CGKeyCode? {
        switch keysym {
        case 0xFFE1: return CGKeyCode(kVK_Shift)
        case 0xFFE2: return CGKeyCode(kVK_RightShift)
        case 0xFFE3: return CGKeyCode(kVK_Control)
        case 0xFFE4: return CGKeyCode(kVK_RightControl)
        case 0xFFE9: return CGKeyCode(kVK_Option)
        case 0xFFEA: return CGKeyCode(kVK_RightOption)
        case 0xFFEB, 0xFFE7: return CGKeyCode(kVK_Command)
        case 0xFFEC: return CGKeyCode(kVK_RightCommand)
        default: return nil
        }
    }

    private static func keyMapping(for keysym: UInt32) -> (CGKeyCode, Bool)? {
        switch keysym {
        case 0xFF08: return (CGKeyCode(kVK_Delete), false)
        case 0xFF09: return (CGKeyCode(kVK_Tab), false)
        case 0xFF0D: return (CGKeyCode(kVK_Return), false)
        case 0xFF1B: return (CGKeyCode(kVK_Escape), false)
        case 0xFFFF: return (CGKeyCode(kVK_ForwardDelete), false)
        case 0xFF50: return (CGKeyCode(kVK_Home), false)
        case 0xFF51: return (CGKeyCode(kVK_LeftArrow), false)
        case 0xFF52: return (CGKeyCode(kVK_UpArrow), false)
        case 0xFF53: return (CGKeyCode(kVK_RightArrow), false)
        case 0xFF54: return (CGKeyCode(kVK_DownArrow), false)
        case 0xFF55: return (CGKeyCode(kVK_PageUp), false)
        case 0xFF56: return (CGKeyCode(kVK_PageDown), false)
        case 0xFF57: return (CGKeyCode(kVK_End), false)
        case 0x0020: return (CGKeyCode(kVK_Space), false)
        default: break
        }

        guard (0x21...0x7E).contains(keysym), let scalar = UnicodeScalar(keysym) else {
            return nil
        }
        return asciiKeyMap[Character(scalar)]
    }

    private static let asciiKeyMap: [Character: (CGKeyCode, Bool)] = [
        "a": (CGKeyCode(kVK_ANSI_A), false), "A": (CGKeyCode(kVK_ANSI_A), true),
        "b": (CGKeyCode(kVK_ANSI_B), false), "B": (CGKeyCode(kVK_ANSI_B), true),
        "c": (CGKeyCode(kVK_ANSI_C), false), "C": (CGKeyCode(kVK_ANSI_C), true),
        "d": (CGKeyCode(kVK_ANSI_D), false), "D": (CGKeyCode(kVK_ANSI_D), true),
        "e": (CGKeyCode(kVK_ANSI_E), false), "E": (CGKeyCode(kVK_ANSI_E), true),
        "f": (CGKeyCode(kVK_ANSI_F), false), "F": (CGKeyCode(kVK_ANSI_F), true),
        "g": (CGKeyCode(kVK_ANSI_G), false), "G": (CGKeyCode(kVK_ANSI_G), true),
        "h": (CGKeyCode(kVK_ANSI_H), false), "H": (CGKeyCode(kVK_ANSI_H), true),
        "i": (CGKeyCode(kVK_ANSI_I), false), "I": (CGKeyCode(kVK_ANSI_I), true),
        "j": (CGKeyCode(kVK_ANSI_J), false), "J": (CGKeyCode(kVK_ANSI_J), true),
        "k": (CGKeyCode(kVK_ANSI_K), false), "K": (CGKeyCode(kVK_ANSI_K), true),
        "l": (CGKeyCode(kVK_ANSI_L), false), "L": (CGKeyCode(kVK_ANSI_L), true),
        "m": (CGKeyCode(kVK_ANSI_M), false), "M": (CGKeyCode(kVK_ANSI_M), true),
        "n": (CGKeyCode(kVK_ANSI_N), false), "N": (CGKeyCode(kVK_ANSI_N), true),
        "o": (CGKeyCode(kVK_ANSI_O), false), "O": (CGKeyCode(kVK_ANSI_O), true),
        "p": (CGKeyCode(kVK_ANSI_P), false), "P": (CGKeyCode(kVK_ANSI_P), true),
        "q": (CGKeyCode(kVK_ANSI_Q), false), "Q": (CGKeyCode(kVK_ANSI_Q), true),
        "r": (CGKeyCode(kVK_ANSI_R), false), "R": (CGKeyCode(kVK_ANSI_R), true),
        "s": (CGKeyCode(kVK_ANSI_S), false), "S": (CGKeyCode(kVK_ANSI_S), true),
        "t": (CGKeyCode(kVK_ANSI_T), false), "T": (CGKeyCode(kVK_ANSI_T), true),
        "u": (CGKeyCode(kVK_ANSI_U), false), "U": (CGKeyCode(kVK_ANSI_U), true),
        "v": (CGKeyCode(kVK_ANSI_V), false), "V": (CGKeyCode(kVK_ANSI_V), true),
        "w": (CGKeyCode(kVK_ANSI_W), false), "W": (CGKeyCode(kVK_ANSI_W), true),
        "x": (CGKeyCode(kVK_ANSI_X), false), "X": (CGKeyCode(kVK_ANSI_X), true),
        "y": (CGKeyCode(kVK_ANSI_Y), false), "Y": (CGKeyCode(kVK_ANSI_Y), true),
        "z": (CGKeyCode(kVK_ANSI_Z), false), "Z": (CGKeyCode(kVK_ANSI_Z), true),
        "0": (CGKeyCode(kVK_ANSI_0), false), ")": (CGKeyCode(kVK_ANSI_0), true),
        "1": (CGKeyCode(kVK_ANSI_1), false), "!": (CGKeyCode(kVK_ANSI_1), true),
        "2": (CGKeyCode(kVK_ANSI_2), false), "@": (CGKeyCode(kVK_ANSI_2), true),
        "3": (CGKeyCode(kVK_ANSI_3), false), "#": (CGKeyCode(kVK_ANSI_3), true),
        "4": (CGKeyCode(kVK_ANSI_4), false), "$": (CGKeyCode(kVK_ANSI_4), true),
        "5": (CGKeyCode(kVK_ANSI_5), false), "%": (CGKeyCode(kVK_ANSI_5), true),
        "6": (CGKeyCode(kVK_ANSI_6), false), "^": (CGKeyCode(kVK_ANSI_6), true),
        "7": (CGKeyCode(kVK_ANSI_7), false), "&": (CGKeyCode(kVK_ANSI_7), true),
        "8": (CGKeyCode(kVK_ANSI_8), false), "*": (CGKeyCode(kVK_ANSI_8), true),
        "9": (CGKeyCode(kVK_ANSI_9), false), "(": (CGKeyCode(kVK_ANSI_9), true),
        "-": (CGKeyCode(kVK_ANSI_Minus), false), "_": (CGKeyCode(kVK_ANSI_Minus), true),
        "=": (CGKeyCode(kVK_ANSI_Equal), false), "+": (CGKeyCode(kVK_ANSI_Equal), true),
        "[": (CGKeyCode(kVK_ANSI_LeftBracket), false), "{": (CGKeyCode(kVK_ANSI_LeftBracket), true),
        "]": (CGKeyCode(kVK_ANSI_RightBracket), false), "}": (CGKeyCode(kVK_ANSI_RightBracket), true),
        "\\": (CGKeyCode(kVK_ANSI_Backslash), false), "|": (CGKeyCode(kVK_ANSI_Backslash), true),
        ";": (CGKeyCode(kVK_ANSI_Semicolon), false), ":": (CGKeyCode(kVK_ANSI_Semicolon), true),
        "'": (CGKeyCode(kVK_ANSI_Quote), false), "\"": (CGKeyCode(kVK_ANSI_Quote), true),
        ",": (CGKeyCode(kVK_ANSI_Comma), false), "<": (CGKeyCode(kVK_ANSI_Comma), true),
        ".": (CGKeyCode(kVK_ANSI_Period), false), ">": (CGKeyCode(kVK_ANSI_Period), true),
        "/": (CGKeyCode(kVK_ANSI_Slash), false), "?": (CGKeyCode(kVK_ANSI_Slash), true),
        "`": (CGKeyCode(kVK_ANSI_Grave), false), "~": (CGKeyCode(kVK_ANSI_Grave), true)
    ]
}
