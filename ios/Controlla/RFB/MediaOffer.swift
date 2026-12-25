import Foundation

/// Builds the media-stream offer (client message 0x1C) that starts Screen Sharing's High
/// Performance stream, and parses the Mac's replies (rectangles of encoding 0x3F2).
///
/// Each leg's offer is a binary property list wrapping a zlib-compressed AVConference
/// protobuf. The field values are the ones Apple's own viewer sends, as documented by the
/// remotex and Marionette projects; this is an independent implementation of that format.
struct MediaOffer {
    struct Leg {
        var ssrc: UInt32
        var toMac: Data     // 46-byte SRTP master key, viewer → Mac
        var fromMac: Data   // 46-byte SRTP master key, Mac → viewer

        static func random() -> Leg {
            func key() -> Data { Data((0 ..< 46).map { _ in UInt8.random(in: 0 ... 255) }) }
            return Leg(ssrc: UInt32.random(in: 1 ... .max), toMac: key(), fromMac: key())
        }
    }

    var callID = UUID()
    var audio = Leg.random()
    var video = Leg.random()
    var width: Int
    var height: Int
    /// Offer HEVC as well as H.264; offered both, the Mac sends HEVC.
    var hevc: Bool
    /// Take HDR (10-bit PQ) pictures, for a display the Mac marked HDR.
    var hdr: Bool

    // MARK: The message

    func message() -> Data {
        let audioPlist = Self.plist(mode: 8, blob: Self.audioBlob(ssrc: audio.ssrc), callID: callID)
        let videoPlist = Self.plist(mode: 7, blob: Self.videoBlob(ssrc: video.ssrc, width: width, height: height, hevc: hevc, hdr: hdr), callID: callID)

        var w = Writer()
        w.u8(0x1C); w.u8(0); w.u16(0)   // length patched below
        w.u16(3)                         // version
        w.u32(0x1 | 0x4)                 // flags: 60 fps, and no pointer in the picture (the phone draws it)
        w.u16(UInt16(audioPlist.count))
        w.u16(UInt16(videoPlist.count))
        w.u16(0)                         // no second display
        w.u32(0)
        w.data.append(withUnsafeBytes(of: callID.uuid) { Data($0) })
        w.data.append(audio.toMac)
        w.data.append(audio.fromMac)
        w.data.append(audioPlist)
        w.data.append(video.toMac)
        w.data.append(video.fromMac)
        w.data.append(videoPlist)
        var data = w.data
        let body = data.count - 4
        data[2] = UInt8(body >> 8)
        data[3] = UInt8(body & 0xFF)
        return data
    }

    // MARK: Replies

    enum Reply {
        case ports(audio: UInt16, video: UInt16, hdr: Bool)
        case answer
        case failure(String)
        case other
    }

    static func parseReply(_ body: Data) -> Reply {
        let b = [UInt8](body)
        guard b.count >= 8 else { return .other }
        func u16(_ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
        func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) << 16 | UInt32(u16(o + 2)) }
        switch u16(0) {
        case 1 where b.count >= 20:
            return .ports(audio: u16(8), video: u16(14), hdr: u32(16) & 0x2 != 0)
        case 2:
            return .answer
        case 3 where b.count >= 16:
            let kind = u32(8), sub = u32(12)
            if kind == 1, sub == 1 { return .failure("Another viewer is already using this Mac's High Performance stream.") }
            if kind == 2 { return .failure("The Mac couldn't set up a video stream for this display.") }
            return .failure("The Mac refused the video stream (\(kind)/\(sub)).")
        default:
            return .other
        }
    }

    // MARK: AVConference blobs

    private static let entries: [(UInt64, UInt64, UInt64?)] = [
        (1, 299, nil), (4074, 0, 16_384), (0, 75_000_000, 524_288), (0, 20_000_000, 98_304),
        (0, 40_000_000, 12_288), (0, 60_000_000, 262_144), (16, 4100, nil), (0, 100_000_000, 1_048_576),
        (4, 6500, nil), (0, 6_000_000, 131_072),
    ]

    private static func common(_ p: inout Protobuf, entries: [(UInt64, UInt64, UInt64?)], field13: UInt64) {
        p.string(6, "Viceroy 1.7.0")
        p.uint(8, 0)
        for e in entries {
            p.message(9) { m in
                m.uint(1, e.0)
                m.uint(2, e.1)
                if let third = e.2 { m.uint(3, third) }
            }
        }
        p.uint(13, field13)
        p.uint(14, 2)
        p.uint(16, 0)
    }

    private static func audioBlob(ssrc: UInt32) -> Data {
        var p = Protobuf()
        p.uint(1, 1)
        p.uint(2, 1)
        p.message(3) { s in
            s.uint(1, UInt64(ssrc))
            s.uint(2, 0)
            s.uint(3, 0)
            s.uint(4, 0x5E7F)   // payload types taken (AAC-ELD among them)
            s.uint(5, 0)
            s.uint(6, 0)
        }
        common(&p, entries: entries, field13: 17_169_649_764_059_066_368)
        return p.data
    }

    private static func videoBlob(ssrc: UInt32, width: Int, height: Int, hevc: Bool, hdr: Bool) -> Data {
        var p = Protobuf()
        p.uint(1, 1)
        p.uint(2, 1)
        p.message(5) { s in
            s.uint(1, UInt64(ssrc))
            s.uint(2, 0)
            // H.264 (payload type 123) always; HEVC (100) too when the iPhone can decode it.
            s.message(3) { c in
                c.uint(1, 123)
                for level: UInt64 in [1, 2, 1, 2] {
                    c.message(2) { e in
                        e.uint(1, 1); e.uint(2, level); e.uint(3, 50_115); e.uint(4, 0)
                    }
                }
                c.string(3, "FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:4/3,5/8;XR:4/3,5/8;")
                c.uint(4, 1)
            }
            if hevc {
                s.message(3) { c in
                    c.uint(1, 100)
                    for level: UInt64 in [1, 2] {
                        c.message(2) { e in
                            e.uint(1, 1); e.uint(2, level); e.uint(3, 50_115); e.uint(4, 0)
                        }
                    }
                    c.string(3, "FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:4/3,5/8;XR:4/3,5/8;")
                    c.uint(4, 14)
                }
            }
            s.uint(4, UInt64(width))
            s.uint(5, UInt64(height))
            s.uint(6, 1)        // one picture per frame (no strips)
            s.uint(7, 1)
            s.uint(8, 63)
            s.uint(9, hdr ? 0b1001 : 0b1)  // SDR, plus HDR mode 3 when wanted
            s.uint(12, 1)
        }
        var ordered = entries
        ordered.insert(ordered.remove(at: 4), at: 0)
        common(&p, entries: ordered, field13: 17_169_649_764_516_085_760)
        return p.data
    }

    private static let endpointInfo: Data = {
        var p = Protobuf()
        p.uint(1, 0)
        p.uint(2, 1)
        p.string(3, "VirtualMac2,1")
        p.string(4, "2215.5.1")
        p.string(5, "25G83")
        return p.data
    }()

    private static func plist(mode: UInt8, blob: Data, callID: UUID) -> Data {
        BinaryPlist.dictionary([
            ("avcMediaStreamOptionRemoteEndpointInfo", .data(endpointInfo)),
            ("avcMediaStreamNegotiatorMode", .int(mode)),
            ("avcMediaStreamNegotiatorMediaBlob", .data(zlibCompress(blob))),
            ("avcMediaStreamOptionCallID", .string(callID.uuidString.uppercased())),
        ])
    }

    private static func zlibCompress(_ data: Data) -> Data {
        var length = compressBound(uLong(data.count))
        var out = [UInt8](repeating: 0, count: Int(length))
        let input = [UInt8](data)
        guard compress2(&out, &length, input, uLong(input.count), Z_DEFAULT_COMPRESSION) == Z_OK else { return Data() }
        return Data(out.prefix(Int(length)))
    }
}

/// Just enough protocol-buffers encoding for the offer: varints and length-delimited fields.
struct Protobuf {
    var data = Data()

    private mutating func varint(_ v: UInt64) {
        var v = v
        while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        data.append(UInt8(v))
    }

    mutating func uint(_ field: UInt64, _ value: UInt64) { varint(field << 3); varint(value) }
    mutating func bytes(_ field: UInt64, _ value: Data) { varint(field << 3 | 2); varint(UInt64(value.count)); data.append(value) }
    mutating func string(_ field: UInt64, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func message(_ field: UInt64, _ build: (inout Protobuf) -> Void) {
        var inner = Protobuf()
        build(&inner)
        bytes(field, inner.data)
    }
}

/// A binary property list holding one flat dictionary of strings → data / small int / string.
enum BinaryPlist {
    enum Value { case data(Data), int(UInt8), string(String) }

    static func dictionary(_ entries: [(String, Value)]) -> Data {
        func marker(_ out: inout Data, _ kind: UInt8, _ count: Int) {
            if count < 15 { out.append(kind | UInt8(count)) }
            else if count < 256 { out.append(contentsOf: [kind | 0x0F, 0x10, UInt8(count)]) }
            else { out.append(contentsOf: [kind | 0x0F, 0x11, UInt8(count >> 8), UInt8(count & 0xFF)]) }
        }
        var out = Data("bplist00".utf8)
        var offsets: [Int] = [out.count]
        let n = entries.count
        marker(&out, 0xD0, n)
        for i in 0 ..< n { out.append(UInt8(1 + i)) }
        for i in 0 ..< n { out.append(UInt8(1 + n + i)) }
        for (key, _) in entries {
            offsets.append(out.count)
            marker(&out, 0x50, key.utf8.count)
            out.append(contentsOf: key.utf8)
        }
        for (_, value) in entries {
            offsets.append(out.count)
            switch value {
            case let .data(d): marker(&out, 0x40, d.count); out.append(d)
            case let .int(v): out.append(contentsOf: [0x10, v])
            case let .string(s): marker(&out, 0x50, s.utf8.count); out.append(contentsOf: s.utf8)
            }
        }
        let table = out.count
        for o in offsets { out.append(contentsOf: [UInt8(o >> 8), UInt8(o & 0xFF)]) }
        out.append(contentsOf: [0, 0, 0, 0, 0, 0, 2, 1])
        var t = Writer()
        t.u64(UInt64(offsets.count)); t.u64(0); t.u64(UInt64(table))
        out.append(t.data)
        return out
    }
}
