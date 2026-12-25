import Foundation

/// Minimal unsigned big integer for the Diffie-Hellman step of Apple's Screen Sharing login.
/// Limbs are 32-bit, least significant first.
public struct BigUInt: Equatable {
    var limbs: [UInt32]

    init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    public init(_ value: UInt32) { self.init(limbs: [value]) }

    /// From big-endian bytes.
    public init(bytes: Data) {
        var limbs = [UInt32](repeating: 0, count: (bytes.count + 3) / 4)
        for (i, byte) in bytes.reversed().enumerated() {
            limbs[i / 4] |= UInt32(byte) << (8 * UInt32(i % 4))
        }
        self.init(limbs: limbs)
    }

    /// Big-endian bytes, left-padded with zeros to `count`.
    public func bytes(count: Int) -> Data {
        var out = Data(count: count)
        for i in 0 ..< count {
            let limb = i / 4
            guard limb < limbs.count else { break }
            out[count - 1 - i] = UInt8((limbs[limb] >> (8 * UInt32(i % 4))) & 0xFF)
        }
        return out
    }

    public static func random(bits: Int) -> BigUInt {
        var limbs = (0 ..< (bits + 31) / 32).map { _ in UInt32.random(in: .min ... .max) }
        limbs[limbs.count - 1] |= 0x8000_0000 >> UInt32((32 - bits % 32) % 32)
        return BigUInt(limbs: limbs)
    }

    private mutating func normalize() {
        while limbs.count > 1, limbs.last == 0 { limbs.removeLast() }
        if limbs.isEmpty { limbs = [0] }
    }

    var bitWidth: Int {
        let top = limbs.last!
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 32
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt32(i % 32)) & 1 == 1
    }

    /// `base^exp mod modulus` using Montgomery multiplication. `modulus` must be odd.
    public static func modPow(_ base: BigUInt, _ exp: BigUInt, _ modulus: BigUInt) -> BigUInt {
        let m = Montgomery(modulus: modulus)
        var result = m.toMontgomery(BigUInt(1))
        let b = m.toMontgomery(base)
        for i in stride(from: exp.bitWidth - 1, through: 0, by: -1) {
            result = m.multiply(result, result)
            if exp.bit(i) { result = m.multiply(result, b) }
        }
        return m.fromMontgomery(result)
    }
}

/// Montgomery arithmetic modulo an odd number N with R = 2^(32·n).
private struct Montgomery {
    let n: [UInt32]
    let count: Int
    let nPrime: UInt32
    let r2: [UInt32]

    init(modulus: BigUInt) {
        n = modulus.limbs
        count = n.count
        // -N^-1 mod 2^32 via Newton iteration.
        var inv: UInt32 = 1
        for _ in 0 ..< 5 { inv = inv &* (2 &- n[0] &* inv) }
        nPrime = 0 &- inv
        // R^2 mod N by repeated doubling of 1.
        var x = [UInt32](repeating: 0, count: n.count)
        x[0] = 1
        for _ in 0 ..< (2 * 32 * n.count) {
            let carry = Montgomery.shiftLeft1(&x)
            if carry || Montgomery.compare(x, n) >= 0 { Montgomery.subtract(&x, n) }
        }
        r2 = x
    }

    func toMontgomery(_ a: BigUInt) -> [UInt32] {
        var limbs = a.limbs
        if limbs.count > count || Montgomery.compare(padded(limbs), n) >= 0 {
            // Reduce a mod N (only needed if a ≥ N; DH values are already smaller).
            limbs = Montgomery.slowMod(limbs, n)
        }
        return multiply(padded(limbs), r2)
    }

    func fromMontgomery(_ a: [UInt32]) -> BigUInt {
        var one = [UInt32](repeating: 0, count: count)
        one[0] = 1
        return BigUInt(limbs: multiply(a, one))
    }

    private func padded(_ a: [UInt32]) -> [UInt32] {
        a.count >= count ? Array(a.prefix(count)) : a + [UInt32](repeating: 0, count: count - a.count)
    }

    /// CIOS Montgomery product a·b·R⁻¹ mod N.
    func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var t = [UInt32](repeating: 0, count: count + 2)
        for i in 0 ..< count {
            var c: UInt64 = 0
            let bi = UInt64(b[i])
            for j in 0 ..< count {
                let s = UInt64(t[j]) + UInt64(a[j]) * bi + c
                t[j] = UInt32(truncatingIfNeeded: s)
                c = s >> 32
            }
            var s = UInt64(t[count]) + c
            t[count] = UInt32(truncatingIfNeeded: s)
            t[count + 1] = UInt32(s >> 32)

            let mi = UInt64(t[0] &* nPrime)
            s = UInt64(t[0]) + mi * UInt64(n[0])
            c = s >> 32
            for j in 1 ..< count {
                s = UInt64(t[j]) + mi * UInt64(n[j]) + c
                t[j - 1] = UInt32(truncatingIfNeeded: s)
                c = s >> 32
            }
            s = UInt64(t[count]) + c
            t[count - 1] = UInt32(truncatingIfNeeded: s)
            t[count] = t[count + 1] &+ UInt32(s >> 32)
        }
        var result = Array(t.prefix(count))
        if t[count] != 0 || Montgomery.compare(result, n) >= 0 { Montgomery.subtract(&result, n) }
        return result
    }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let len = max(a.count, b.count)
        for i in stride(from: len - 1, through: 0, by: -1) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0 ..< a.count {
            let d = Int64(a[i]) - Int64(i < b.count ? b[i] : 0) - borrow
            a[i] = UInt32(truncatingIfNeeded: d)
            borrow = d < 0 ? 1 : 0
        }
    }

    @discardableResult
    static func shiftLeft1(_ a: inout [UInt32]) -> Bool {
        var carry: UInt32 = 0
        for i in 0 ..< a.count {
            let next = a[i] >> 31
            a[i] = (a[i] << 1) | carry
            carry = next
        }
        return carry != 0
    }

    /// Bitwise long division remainder; only used for out-of-range inputs.
    static func slowMod(_ a: [UInt32], _ m: [UInt32]) -> [UInt32] {
        var r = [UInt32](repeating: 0, count: m.count)
        let value = BigUInt(limbs: a)
        for i in stride(from: value.bitWidth - 1, through: 0, by: -1) {
            let carry = shiftLeft1(&r)
            if value.bit(i) { r[0] |= 1 }
            if carry || compare(r, m) >= 0 { subtract(&r, m) }
        }
        return r
    }
}
