import CommonCrypto
import Foundation

/// SRTP / SRTCP with AES_CM_256_HMAC_SHA1_80 (RFC 3711, RFC 6188), as Screen Sharing's media
/// stream uses it. One context per direction per leg, keyed from a 46-byte master key
/// (32 bytes of AES-256 key, then 14 bytes of salt).
public final class SRTPContext {
    private let rtpKey: CCCryptorRef
    private let rtpSalt: [UInt8]
    private let rtpAuth: [UInt8]
    private let rtcpKey: CCCryptorRef
    private let rtcpSalt: [UInt8]
    private let rtcpAuth: [UInt8]

    // Rollover state for the one SSRC this context receives.
    private var ssrc: UInt32?
    private var roc: UInt32 = 0
    private var highest: UInt16 = 0
    private var rtcpIndex: UInt32 = 0

    public init?(master: Data) {
        guard master.count == 46 || master.count == 30 else { return nil }
        let keyLength = master.count - 14
        let key = [UInt8](master.prefix(keyLength)), salt = [UInt8](master.suffix(14))
        guard let kdf = Self.ecb(key: key) else { return nil }
        defer { CCCryptorRelease(kdf) }
        func derive(_ label: UInt8, _ length: Int) -> [UInt8] {
            var iv = salt + [0, 0]
            iv[7] ^= label
            return Self.keystream(kdf, iv: iv, count: length)
        }
        guard let rk = Self.ecb(key: derive(0, keyLength)), let ck = Self.ecb(key: derive(3, keyLength)) else { return nil }
        rtpKey = rk
        rtpAuth = derive(1, 20)
        rtpSalt = derive(2, 14)
        rtcpKey = ck
        rtcpAuth = derive(4, 20)
        rtcpSalt = derive(5, 14)
    }

    deinit {
        CCCryptorRelease(rtpKey)
        CCCryptorRelease(rtcpKey)
    }

    /// Authenticates and decrypts an SRTP packet; returns the plain RTP packet.
    public func unprotectRTP(_ packet: Data) -> Data? {
        let p = [UInt8](packet)
        guard p.count >= 12 + 10, p[0] >> 6 == 2 else { return nil }
        var header = 12 + 4 * Int(p[0] & 0x0F)
        if p[0] & 0x10 != 0 {
            guard p.count >= header + 4 + 10 else { return nil }
            header += 4 + 4 * (Int(p[header + 2]) << 8 | Int(p[header + 3]))
        }
        let end = p.count - 10
        guard header <= end else { return nil }
        let seq = UInt16(p[2]) << 8 | UInt16(p[3])
        let packetSSRC = UInt32(p[8]) << 24 | UInt32(p[9]) << 16 | UInt32(p[10]) << 8 | UInt32(p[11])

        // Guess the rollover counter (RFC 3711, appendix A).
        if ssrc != packetSSRC {
            ssrc = packetSSRC
            roc = 0
            highest = seq
        }
        var guess = roc
        let distance = Int(seq) - Int(highest)
        if distance < -32768 { guess = roc &+ 1 } else if distance > 32768, roc > 0 { guess = roc &- 1 }

        var mac = [UInt8](p[0 ..< end])
        mac += [UInt8(guess >> 24), UInt8(guess >> 16 & 0xFF), UInt8(guess >> 8 & 0xFF), UInt8(guess & 0xFF)]
        guard Self.hmac(rtpAuth, mac).prefix(10) == p[end...].prefix(10) else { return nil }

        if guess == roc, seq &- highest < 0x8000 { highest = seq }
        else if guess == roc &+ 1 { roc = guess; highest = seq }

        let index = UInt64(guess) << 16 | UInt64(seq)
        var iv = rtpSalt + [0, 0]
        for i in 0 ..< 4 { iv[4 + i] ^= UInt8(packetSSRC >> (24 - 8 * UInt32(i)) & 0xFF) }
        for i in 0 ..< 6 { iv[8 + i] ^= UInt8(index >> (40 - 8 * UInt64(i)) & 0xFF) }
        var out = [UInt8](p[0 ..< end])
        let stream = Self.keystream(rtpKey, iv: iv, count: end - header)
        for i in 0 ..< stream.count { out[header + i] ^= stream[i] }
        return Data(out)
    }

    /// Encrypts and authenticates one RTCP compound packet for sending.
    public func protectRTCP(_ packet: Data) -> Data {
        var p = [UInt8](packet)
        let sender = UInt32(p[4]) << 24 | UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7])
        rtcpIndex = (rtcpIndex &+ 1) & 0x7FFF_FFFF
        let index = rtcpIndex
        var iv = rtcpSalt + [0, 0]
        for i in 0 ..< 4 { iv[4 + i] ^= UInt8(sender >> (24 - 8 * UInt32(i)) & 0xFF) }
        for i in 0 ..< 4 { iv[10 + i] ^= UInt8(index >> (24 - 8 * UInt32(i)) & 0xFF) }
        let stream = Self.keystream(rtcpKey, iv: iv, count: p.count - 8)
        for i in 0 ..< stream.count { p[8 + i] ^= stream[i] }
        let e = index | 0x8000_0000
        p += [UInt8(e >> 24), UInt8(e >> 16 & 0xFF), UInt8(e >> 8 & 0xFF), UInt8(e & 0xFF)]
        p += Self.hmac(rtcpAuth, p).prefix(10)
        return Data(p)
    }

    // MARK: Primitives

    private static func ecb(key: [UInt8]) -> CCCryptorRef? {
        var ref: CCCryptorRef?
        let status = CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                                     key, key.count, nil, &ref)
        return status == kCCSuccess ? ref : nil
    }

    /// AES counter-mode keystream starting at the 16-byte counter block `iv` (big-endian increment
    /// of the low 16 bits, which is all a packet ever needs).
    private static func keystream(_ cryptor: CCCryptorRef, iv: [UInt8], count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        let blocks = (count + 15) / 16
        var counters = [UInt8](repeating: 0, count: blocks * 16)
        let base = UInt32(iv[14]) << 8 | UInt32(iv[15])
        for b in 0 ..< blocks {
            for i in 0 ..< 14 { counters[b * 16 + i] = iv[i] }
            let c = base &+ UInt32(b)
            counters[b * 16 + 14] = UInt8(c >> 8 & 0xFF)
            counters[b * 16 + 15] = UInt8(c & 0xFF)
        }
        var out = [UInt8](repeating: 0, count: counters.count)
        var moved = 0
        CCCryptorUpdate(cryptor, counters, counters.count, &out, out.count, &moved)
        return Array(out.prefix(count))
    }

    private static func hmac(_ key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key, key.count, data, data.count, &out)
        return out
    }
}
