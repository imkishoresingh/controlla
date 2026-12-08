import AppKit
import ApplicationServices
import ControllaKit
import CoreGraphics
import Foundation

/// Turns the phone's input messages into real mouse and keyboard events on the phone display.
/// Needs the Accessibility permission. Use from one queue.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var displayID: CGDirectDisplayID?
    private var position = CGPoint.zero
    private var pressed: PointerButton?
    private var flags: CGEventFlags = []

    // Double-click tracking.
    private var lastClickTime = Date.distantPast
    private var lastClickPoint = CGPoint.zero
    private var lastClickButton: PointerButton?
    private var clickCount: Int64 = 1

    /// True when macOS lets this app post events; asks once (System Settings prompt) if not.
    static func ensureTrusted() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func setDisplay(_ id: CGDirectDisplayID?) {
        displayID = id
        if id == nil { releaseAll() }
    }

    func handle(_ message: Message) {
        switch message {
        case let .pointer(kind, x, y, button): pointer(kind, x: x, y: y, button: button)
        case let .scroll(dx, dy): scroll(dx: dx, dy: dy)
        case let .key(usage, down): key(usage, down: down)
        case let .text(text): type(text)
        default: break
        }
    }

    /// Lets go of anything still held, so a dropped connection never leaves a button or key stuck.
    func releaseAll() {
        if let pressed { post(mouseType(.up, pressed), button: pressed) }
        pressed = nil
        for (flag, code) in Self.modifierKeys where flags.contains(flag) {
            CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
        }
        flags = []
    }

    // MARK: Pointer

    private func pointer(_ kind: PointerKind, x: Float, y: Float, button: PointerButton) {
        guard let displayID else { return }
        let b = CGDisplayBounds(displayID)
        let nx = CGFloat(min(max(x, 0), 1)), ny = CGFloat(min(max(y, 0), 1))
        position = CGPoint(x: b.minX + nx * (b.width - 1), y: b.minY + ny * (b.height - 1))

        switch kind {
        case .move:
            post(pressed.map { mouseType(.drag, $0) } ?? .mouseMoved, button: pressed ?? .left)
        case .down:
            if let pressed, pressed != button { post(mouseType(.up, pressed), button: pressed) }
            let now = Date()
            if button == lastClickButton, now.timeIntervalSince(lastClickTime) < NSEvent.doubleClickInterval,
               hypot(position.x - lastClickPoint.x, position.y - lastClickPoint.y) < 6 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            lastClickTime = now
            lastClickPoint = position
            lastClickButton = button
            pressed = button
            post(mouseType(.down, button), button: button)
        case .up:
            post(mouseType(.up, button), button: button)
            if pressed == button { pressed = nil }
        }
    }

    private enum Phase { case down, up, drag }

    private func mouseType(_ phase: Phase, _ button: PointerButton) -> CGEventType {
        switch (phase, button) {
        case (.down, .left): return .leftMouseDown
        case (.up, .left): return .leftMouseUp
        case (.drag, .left): return .leftMouseDragged
        case (.down, .right): return .rightMouseDown
        case (.up, .right): return .rightMouseUp
        case (.drag, .right): return .rightMouseDragged
        case (.down, .middle): return .otherMouseDown
        case (.up, .middle): return .otherMouseUp
        case (.drag, .middle): return .otherMouseDragged
        }
    }

    private func post(_ type: CGEventType, button: PointerButton) {
        let cgButton: CGMouseButton = button == .left ? .left : (button == .right ? .right : .center)
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: cgButton) else { return }
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: clickCount) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // MARK: Scroll

    private var scrollRemainder = (x: Float(0), y: Float(0))

    private func scroll(dx: Float, dy: Float) {
        // The phone sends display pixels, positive meaning "content follows the finger down/right",
        // which is what a positive pixel-unit wheel delta does. Convert pixels to points.
        var scale: Float = 1
        if let displayID, let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            scale = Float(mode.pixelWidth) / Float(mode.width)
        }
        scrollRemainder.x += dx / scale
        scrollRemainder.y += dy / scale
        let ix = Int32(scrollRemainder.x), iy = Int32(scrollRemainder.y)
        guard ix != 0 || iy != 0 else { return }
        scrollRemainder.x -= Float(ix)
        scrollRemainder.y -= Float(iy)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: iy, wheel2: ix, wheel3: 0) else { return }
        event.location = position
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // MARK: Keyboard

    private static let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
        (.maskCommand, 0x37), (.maskShift, 0x38), (.maskAlternate, 0x3A), (.maskControl, 0x3B),
    ]

    private func key(_ usage: UInt16, down: Bool) {
        guard let code = HIDKeycodes.keyCode(forUsage: usage) else { return }
        if let flag = HIDKeycodes.modifierFlag(forUsage: usage) {
            if down { flags.insert(flag) } else { flags.remove(flag) }
        }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func type(_ text: String) {
        for character in text {
            let units = Array(String(character).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.post(tap: .cghidEventTap)
            }
        }
    }
}

/// USB HID keyboard usages (page 0x07) to macOS virtual key codes.
enum HIDKeycodes {
    static func keyCode(forUsage usage: UInt16) -> CGKeyCode? { table[usage] }

    static func modifierFlag(forUsage usage: UInt16) -> CGEventFlags? {
        switch usage {
        case 0xE0, 0xE4: return .maskControl
        case 0xE1, 0xE5: return .maskShift
        case 0xE2, 0xE6: return .maskAlternate
        case 0xE3, 0xE7: return .maskCommand
        default: return nil
        }
    }

    private static let table: [UInt16: CGKeyCode] = [
        // Letters a–z
        0x04: 0x00, 0x05: 0x0B, 0x06: 0x08, 0x07: 0x02, 0x08: 0x0E, 0x09: 0x03, 0x0A: 0x05, 0x0B: 0x04,
        0x0C: 0x22, 0x0D: 0x26, 0x0E: 0x28, 0x0F: 0x25, 0x10: 0x2E, 0x11: 0x2D, 0x12: 0x1F, 0x13: 0x23,
        0x14: 0x0C, 0x15: 0x0F, 0x16: 0x01, 0x17: 0x11, 0x18: 0x20, 0x19: 0x09, 0x1A: 0x0D, 0x1B: 0x07,
        0x1C: 0x10, 0x1D: 0x06,
        // 1–9, 0
        0x1E: 0x12, 0x1F: 0x13, 0x20: 0x14, 0x21: 0x15, 0x22: 0x17, 0x23: 0x16, 0x24: 0x1A, 0x25: 0x1C,
        0x26: 0x19, 0x27: 0x1D,
        // Return, Escape, Delete, Tab, Space
        0x28: 0x24, 0x29: 0x35, 0x2A: 0x33, 0x2B: 0x30, 0x2C: 0x31,
        // - = [ ] \ (non-US #) ; ' ` , . /
        0x2D: 0x1B, 0x2E: 0x18, 0x2F: 0x21, 0x30: 0x1E, 0x31: 0x2A, 0x32: 0x2A, 0x33: 0x29, 0x34: 0x27,
        0x35: 0x32, 0x36: 0x2B, 0x37: 0x2F, 0x38: 0x2C,
        // Caps Lock, F1–F12
        0x39: 0x39, 0x3A: 0x7A, 0x3B: 0x78, 0x3C: 0x63, 0x3D: 0x76, 0x3E: 0x60, 0x3F: 0x61, 0x40: 0x62,
        0x41: 0x64, 0x42: 0x65, 0x43: 0x6D, 0x44: 0x67, 0x45: 0x6F,
        // Insert(Help), Home, Page Up, Forward Delete, End, Page Down, arrows
        0x49: 0x72, 0x4A: 0x73, 0x4B: 0x74, 0x4C: 0x75, 0x4D: 0x77, 0x4E: 0x79,
        0x4F: 0x7C, 0x50: 0x7B, 0x51: 0x7D, 0x52: 0x7E,
        // Keypad
        0x53: 0x47, 0x54: 0x4B, 0x55: 0x43, 0x56: 0x4E, 0x57: 0x45, 0x58: 0x4C, 0x59: 0x53, 0x5A: 0x54,
        0x5B: 0x55, 0x5C: 0x56, 0x5D: 0x57, 0x5E: 0x58, 0x5F: 0x59, 0x60: 0x5B, 0x61: 0x5C, 0x62: 0x52,
        0x63: 0x41, 0x67: 0x51,
        // Non-US backslash, F13–F20
        0x64: 0x0A, 0x68: 0x69, 0x69: 0x6B, 0x6A: 0x71, 0x6B: 0x6A, 0x6C: 0x40, 0x6D: 0x4F, 0x6E: 0x50,
        0x6F: 0x5A,
        // Volume
        0x7F: 0x4A, 0x80: 0x48, 0x81: 0x49,
        // Modifiers: left Ctrl, Shift, Option, Cmd; right Ctrl, Shift, Option, Cmd
        0xE0: 0x3B, 0xE1: 0x38, 0xE2: 0x3A, 0xE3: 0x37, 0xE4: 0x3E, 0xE5: 0x3C, 0xE6: 0x3D, 0xE7: 0x36,
    ]
}
