import Foundation

/// Maps USB HID keyboard usages and typed characters to X11 keysyms, the way macOS Screen
/// Sharing expects them (Command is Super, Option is Meta).
enum Keysyms {
    static let shiftL: UInt32 = 0xFFE1

    static func isShift(_ usage: UInt16) -> Bool { usage == 0xE1 || usage == 0xE5 }

    private static let special: [UInt16: UInt32] = [
        0x28: 0xFF0D, 0x29: 0xFF1B, 0x2A: 0xFF08, 0x2B: 0xFF09, 0x2C: 0x0020, 0x39: 0xFFE5,
        0x49: 0xFF63, 0x4A: 0xFF50, 0x4B: 0xFF55, 0x4C: 0xFFFF, 0x4D: 0xFF57, 0x4E: 0xFF56,
        0x4F: 0xFF53, 0x50: 0xFF51, 0x51: 0xFF54, 0x52: 0xFF52,
        0x58: 0xFF8D, 0x54: 0xFFAF, 0x55: 0xFFAA, 0x56: 0xFFAD, 0x57: 0xFFAB, 0x63: 0xFFAE, 0x67: 0xFFBD,
        0xE0: 0xFFE3, 0xE1: 0xFFE1, 0xE2: 0xFFE7, 0xE3: 0xFFEB,
        0xE4: 0xFFE4, 0xE5: 0xFFE2, 0xE6: 0xFFE8, 0xE7: 0xFFEC,
    ]

    /// Printable keys: usage → (unshifted, shifted) characters on a US layout.
    private static let printable: [UInt16: (Character, Character)] = {
        var m: [UInt16: (Character, Character)] = [:]
        for i in 0 ..< 26 {
            let lower = Character(UnicodeScalar(UInt8(97 + i)))
            m[UInt16(0x04 + i)] = (lower, Character(lower.uppercased()))
        }
        let digits: [(Character, Character)] = [("1", "!"), ("2", "@"), ("3", "#"), ("4", "$"), ("5", "%"),
                                               ("6", "^"), ("7", "&"), ("8", "*"), ("9", "("), ("0", ")")]
        for (i, pair) in digits.enumerated() { m[UInt16(0x1E + i)] = pair }
        let symbols: [UInt16: (Character, Character)] = [
            0x2D: ("-", "_"), 0x2E: ("=", "+"), 0x2F: ("[", "{"), 0x30: ("]", "}"), 0x31: ("\\", "|"),
            0x33: (";", ":"), 0x34: ("'", "\""), 0x35: ("`", "~"), 0x36: (",", "<"), 0x37: (".", ">"), 0x38: ("/", "?"),
        ]
        m.merge(symbols) { a, _ in a }
        // Keypad digits and dot.
        for i in 0 ..< 9 { m[UInt16(0x59 + i)] = (Character("\(i + 1)"), Character("\(i + 1)")) }
        m[0x62] = ("0", "0"); m[0x63] = (".", ".")
        return m
    }()

    /// The keysym for a key, given whether Shift is held. The Mac derives Shift from the keysym,
    /// so a shifted key must be sent as its shifted character.
    static func forUsage(_ usage: UInt16, shift: Bool) -> UInt32? {
        if (0x3A ... 0x45).contains(usage) { return 0xFFBE + UInt32(usage - 0x3A) } // F1–F12
        if (0x68 ... 0x6F).contains(usage) { return 0xFFCA + UInt32(usage - 0x68) } // F13–F20
        if let pair = printable[usage] {
            return forCharacter(shift ? pair.1 : pair.0)
        }
        return special[usage]
    }

    /// The keysym that types `c`.
    static func forCharacter(_ c: Character) -> UInt32? {
        if c == "\n" || c == "\r" { return 0xFF0D }
        if c == "\t" { return 0xFF09 }
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return nil }
        let v = scalar.value
        if (0x20 ... 0x7E).contains(v) || (0xA0 ... 0xFF).contains(v) { return v }
        return 0x0100_0000 | v
    }
}
