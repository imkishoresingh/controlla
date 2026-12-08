import ControllaKit
import XCTest

final class MessageTests: XCTestCase {
    let samples: [Message] = [
        .hello(version: 1, deviceName: "Kish’s iPhone", supportsHEVC: true),
        .authRequest(username: "kish", password: "p@ss wörd"),
        .authResult(ok: false, reason: "Invalid username or password"),
        .notice("Screen Recording permission missing"),
        .displayRequest(widthPx: 1206, heightPx: 2622, scale: 2, orientation: .portrait, arrangement: .left),
        .videoConfig(width: 1206, height: 2622, codec: .h264, parameterSets: [Data([0x67, 1, 2]), Data([0x68, 3])]),
        .videoFrame(ptsMicros: 123_456_789, keyframe: true, data: Data(repeating: 0xAB, count: 5000)),
        .requestKeyframe,
        .displayLayout(x: 0, y: 0, width: 603, height: 1311, unionWidth: 2313, unionHeight: 1311),
        .pointer(kind: .down, x: 0.25, y: 0.75, button: .right),
        .scroll(dx: -3.5, dy: 12),
        .key(hidUsage: 0x28, down: true),
        .text("héllo 👋"),
        .ping(42),
        .pong(42),
        .bye("Disconnected"),
    ]

    func testRoundTripEachMessage() throws {
        for m in samples {
            var parser = FrameParser()
            let out = try parser.append(m.encodeFrame())
            XCTAssertEqual(out, [m])
        }
    }

    func testStreamSplitIntoTinyChunks() throws {
        var stream = Data()
        for m in samples { stream.append(m.encodeFrame()) }
        var parser = FrameParser()
        var out: [Message] = []
        var i = stream.startIndex
        while i < stream.endIndex {
            let end = min(i + 7, stream.endIndex)
            out += try parser.append(stream.subdata(in: i ..< end))
            i = end
        }
        XCTAssertEqual(out, samples)
    }

    func testWireFormatIsLittleEndian() {
        let frame = Message.ping(0x0102030405060708).encodeFrame()
        XCTAssertEqual(Array(frame), [9, 0, 0, 0, 0x30, 8, 7, 6, 5, 4, 3, 2, 1])
    }

    func testRejectsOversizedFrame() {
        var parser = FrameParser()
        XCTAssertThrowsError(try parser.append(Data([0xFF, 0xFF, 0xFF, 0x7F, 0x01])))
    }

    func testDisplayRequestWithoutArrangementDefaultsToRight() throws {
        // v1 clients sent no arrangement byte.
        var w = ByteWriter()
        w.u32(1206); w.u32(2622); w.u8(2); w.u8(1)
        let m = try Message.decode(type: 0x10, payload: w.data)
        XCTAssertEqual(m, .displayRequest(widthPx: 1206, heightPx: 2622, scale: 2, orientation: .landscape, arrangement: .right))
    }

    func testTruncatedPayloadThrows() {
        XCTAssertThrowsError(try Message.decode(type: 0x10, payload: Data([1, 2, 3])))
    }
}
