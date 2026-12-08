import Foundation

public enum Controlla {
    public static let protocolVersion: UInt16 = 1
    public static let serviceType = "_controlla._tcp"
    public static let defaultPort: UInt16 = 47800
    public static let maxFrameLength = 16 * 1024 * 1024
}

public enum VideoCodec: UInt8 {
    case h264 = 1
    case hevc = 2
}

public enum PointerKind: UInt8 {
    case move = 0
    case down = 1
    case up = 2
}

public enum PointerButton: UInt8 {
    case left = 0
    case right = 1
    case middle = 2
}

public enum Orientation: UInt8 {
    case portrait = 0
    case landscape = 1
}

/// Where the phone display goes relative to the Mac's main display.
public enum Arrangement: UInt8, CaseIterable {
    case right = 0
    case left = 1
    case above = 2
}

public enum Message: Equatable {
    case hello(version: UInt16, deviceName: String, supportsHEVC: Bool)
    case authRequest(username: String, password: String)
    case authResult(ok: Bool, reason: String)
    case notice(String)
    case displayRequest(widthPx: UInt32, heightPx: UInt32, scale: UInt8, orientation: Orientation, arrangement: Arrangement)
    case videoConfig(width: UInt32, height: UInt32, codec: VideoCodec, parameterSets: [Data])
    case videoFrame(ptsMicros: UInt64, keyframe: Bool, data: Data)
    case requestKeyframe
    /// Where the phone display sits inside Screen Sharing's framebuffer (the union of all
    /// displays), in framebuffer pixels with the origin at the top-left of the union.
    case displayLayout(x: Float, y: Float, width: Float, height: Float, unionWidth: Float, unionHeight: Float)
    case pointer(kind: PointerKind, x: Float, y: Float, button: PointerButton)
    case scroll(dx: Float, dy: Float)
    case key(hidUsage: UInt16, down: Bool)
    case text(String)
    case ping(UInt64)
    case pong(UInt64)
    case bye(String)

    public enum TypeCode: UInt8 {
        case hello = 0x01, authRequest = 0x02, authResult = 0x03, notice = 0x04
        case displayRequest = 0x10, videoConfig = 0x11, videoFrame = 0x12, requestKeyframe = 0x13, displayLayout = 0x14
        case pointer = 0x20, scroll = 0x21, key = 0x22, text = 0x23
        case ping = 0x30, pong = 0x31, bye = 0x3F
    }

    public var typeCode: TypeCode {
        switch self {
        case .hello: return .hello
        case .authRequest: return .authRequest
        case .authResult: return .authResult
        case .notice: return .notice
        case .displayRequest: return .displayRequest
        case .videoConfig: return .videoConfig
        case .videoFrame: return .videoFrame
        case .requestKeyframe: return .requestKeyframe
        case .displayLayout: return .displayLayout
        case .pointer: return .pointer
        case .scroll: return .scroll
        case .key: return .key
        case .text: return .text
        case .ping: return .ping
        case .pong: return .pong
        case .bye: return .bye
        }
    }

    /// Payload bytes only (no length / type header).
    public func encodePayload() -> Data {
        var w = ByteWriter()
        switch self {
        case let .hello(version, name, hevc):
            w.u16(version); w.string(name); w.u8(hevc ? 1 : 0)
        case let .authRequest(user, pass):
            w.string(user); w.string(pass)
        case let .authResult(ok, reason):
            w.bool(ok); w.string(reason)
        case let .notice(text):
            w.string(text)
        case let .displayRequest(width, height, scale, orientation, arrangement):
            w.u32(width); w.u32(height); w.u8(scale); w.u8(orientation.rawValue); w.u8(arrangement.rawValue)
        case let .videoConfig(width, height, codec, sets):
            w.u32(width); w.u32(height); w.u8(codec.rawValue)
            w.u8(UInt8(min(sets.count, 255)))
            for s in sets.prefix(255) { w.blob(s) }
        case let .videoFrame(pts, key, data):
            w.u64(pts); w.bool(key); w.blob(data)
        case .requestKeyframe:
            break
        case let .displayLayout(x, y, width, height, uw, uh):
            w.f32(x); w.f32(y); w.f32(width); w.f32(height); w.f32(uw); w.f32(uh)
        case let .pointer(kind, x, y, button):
            w.u8(kind.rawValue); w.f32(x); w.f32(y); w.u8(button.rawValue)
        case let .scroll(dx, dy):
            w.f32(dx); w.f32(dy)
        case let .key(usage, down):
            w.u16(usage); w.bool(down)
        case let .text(text):
            w.string(text)
        case let .ping(ts), let .pong(ts):
            w.u64(ts)
        case let .bye(reason):
            w.string(reason)
        }
        return w.data
    }

    /// Full frame: `u32 length` + `u8 type` + payload.
    public func encodeFrame() -> Data {
        let payload = encodePayload()
        var w = ByteWriter(capacity: payload.count + 5)
        w.u32(UInt32(payload.count + 1))
        w.u8(typeCode.rawValue)
        var data = w.data
        data.append(payload)
        return data
    }

    public static func decode(type rawType: UInt8, payload: Data) throws -> Message {
        guard let type = TypeCode(rawValue: rawType) else { throw ProtocolError.unknownType(rawType) }
        var r = ByteReader(payload)
        switch type {
        case .hello:
            let v = try r.u16(); let n = try r.string(); let f = try r.u8()
            return .hello(version: v, deviceName: n, supportsHEVC: f & 1 != 0)
        case .authRequest:
            return .authRequest(username: try r.string(), password: try r.string())
        case .authResult:
            return .authResult(ok: try r.bool(), reason: try r.string())
        case .notice:
            return .notice(try r.string())
        case .displayRequest:
            let w = try r.u32(); let h = try r.u32(); let s = try r.u8()
            let o = Orientation(rawValue: try r.u8()) ?? .portrait
            // Older clients stop after orientation.
            let a = r.remaining > 0 ? Arrangement(rawValue: try r.u8()) ?? .right : .right
            return .displayRequest(widthPx: w, heightPx: h, scale: s, orientation: o, arrangement: a)
        case .videoConfig:
            let w = try r.u32(); let h = try r.u32()
            let codec = VideoCodec(rawValue: try r.u8()) ?? .h264
            let count = Int(try r.u8())
            var sets: [Data] = []
            for _ in 0 ..< count { sets.append(try r.blob()) }
            return .videoConfig(width: w, height: h, codec: codec, parameterSets: sets)
        case .videoFrame:
            return .videoFrame(ptsMicros: try r.u64(), keyframe: try r.bool(), data: try r.blob())
        case .requestKeyframe:
            return .requestKeyframe
        case .displayLayout:
            return .displayLayout(x: try r.f32(), y: try r.f32(), width: try r.f32(), height: try r.f32(),
                                  unionWidth: try r.f32(), unionHeight: try r.f32())
        case .pointer:
            let kind = PointerKind(rawValue: try r.u8()) ?? .move
            let x = try r.f32(); let y = try r.f32()
            let button = PointerButton(rawValue: try r.u8()) ?? .left
            return .pointer(kind: kind, x: x, y: y, button: button)
        case .scroll:
            return .scroll(dx: try r.f32(), dy: try r.f32())
        case .key:
            return .key(hidUsage: try r.u16(), down: try r.bool())
        case .text:
            return .text(try r.string())
        case .ping:
            return .ping(try r.u64())
        case .pong:
            return .pong(try r.u64())
        case .bye:
            return .bye(try r.string())
        }
    }
}

/// Incremental parser: feed arbitrary chunks of the TCP stream, get whole messages out.
public struct FrameParser {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) throws -> [Message] {
        buffer.append(chunk)
        var out: [Message] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            var length = 0
            for i in 0 ..< 4 { length |= Int(buffer[start + i]) << (8 * i) }
            guard length >= 1, length <= Controlla.maxFrameLength else { throw ProtocolError.frameTooLarge(length) }
            guard buffer.count >= 4 + length else { break }
            let type = buffer[start + 4]
            let payload = buffer.subdata(in: (start + 5) ..< (start + 4 + length))
            buffer.removeSubrange(start ..< (start + 4 + length))
            out.append(try Message.decode(type: type, payload: payload))
        }
        if buffer.isEmpty { buffer = Data() } // reset indices
        return out
    }
}
