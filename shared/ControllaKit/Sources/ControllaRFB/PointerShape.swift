import Foundation
import zlib

/// A shape of the Mac's pointer, one pixel for each point.
public struct PointerShape: Equatable {
    public let width: Int, height: Int
    /// The pixel that points.
    public let hotspotX: Int, hotspotY: Int
    /// BGRA with the colours already multiplied by alpha, `width * 4` bytes a row.
    public let pixels: Data

    private static let largestSide = 512

    /// Reads a shape as Screen Sharing sends it: a zlib stream of its own with four bytes for each
    /// pixel (blue, green, red and one that means nothing), then a plane with the alpha of each.
    public init?(width: Int, height: Int, hotspotX: Int, hotspotY: Int, compressed: Data) {
        guard (1 ... Self.largestSide).contains(width), (1 ... Self.largestSide).contains(height) else { return nil }
        let count = width * height
        guard let raw = Self.inflated(compressed, count: count * 5) else { return nil }
        var pixels = [UInt8](repeating: 0, count: count * 4)
        for i in 0 ..< count {
            let alpha = UInt32(raw[count * 4 + i])
            for c in 0 ..< 3 { pixels[i * 4 + c] = UInt8((UInt32(raw[i * 4 + c]) * alpha + 127) / 255) }
            pixels[i * 4 + 3] = UInt8(alpha)
        }
        self.width = width
        self.height = height
        self.hotspotX = min(max(hotspotX, 0), width - 1)
        self.hotspotY = min(max(hotspotY, 0), height - 1)
        self.pixels = Data(pixels)
    }

    /// Exactly `count` bytes, or nil if the stream is damaged or shorter.
    private static func inflated(_ data: Data, count: Int) -> [UInt8]? {
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var input = [UInt8](data), output = [UInt8](repeating: 0, count: count)
        let complete = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(target.count)
                let status = inflate(&stream, Z_SYNC_FLUSH)
                return (status == Z_OK || status == Z_STREAM_END) && stream.avail_out == 0
            }
        }
        return complete ? output : nil
    }
}
