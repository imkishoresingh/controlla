import Foundation

public enum ProtocolError: Error, Equatable {
    case truncated
    case unknownType(UInt8)
    case frameTooLarge(Int)
    case invalidString
}

/// Little-endian binary writer.
public struct ByteWriter {
    public private(set) var data = Data()

    public init(capacity: Int = 64) { data.reserveCapacity(capacity) }

    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func bool(_ v: Bool) { data.append(v ? 1 : 0) }
    public mutating func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }

    public mutating func string(_ s: String) {
        var bytes = Data(s.utf8)
        if bytes.count > Int(UInt16.max) { bytes = bytes.prefix(Int(UInt16.max)) }
        u16(UInt16(bytes.count))
        data.append(bytes)
    }

    public mutating func blob(_ d: Data) {
        u32(UInt32(d.count))
        data.append(d)
    }
}

/// Little-endian binary reader over a Data slice.
public struct ByteReader {
    private let data: Data
    private var offset: Int

    public init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    public var remaining: Int { data.endIndex - offset }

    private mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw ProtocolError.truncated }
        let slice = data[offset ..< offset + n]
        offset += n
        return slice
    }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let bytes = try take(MemoryLayout<T>.size)
        var value: T = 0
        for (i, b) in bytes.enumerated() { value |= T(b) << (8 * i) }
        return value
    }

    public mutating func u8() throws -> UInt8 { try integer(UInt8.self) }
    public mutating func bool() throws -> Bool { try u8() != 0 }
    public mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
    public mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
    public mutating func u64() throws -> UInt64 { try integer(UInt64.self) }
    public mutating func f32() throws -> Float { Float(bitPattern: try u32()) }

    public mutating func string() throws -> String {
        let n = Int(try u16())
        guard let s = String(data: try take(n), encoding: .utf8) else { throw ProtocolError.invalidString }
        return s
    }

    public mutating func blob() throws -> Data {
        let n = Int(try u32())
        return Data(try take(n))
    }
}
