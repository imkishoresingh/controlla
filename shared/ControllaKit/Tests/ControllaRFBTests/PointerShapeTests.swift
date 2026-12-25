import ControllaRFB
import XCTest

final class PointerShapeTests: XCTestCase {
    /// 2×2: opaque red, half-transparent white, nothing, opaque blue. The unused fourth bytes hold
    /// junk, as a Mac's may.
    let sample = Data(hex: "789c6360f8cff0ffff7f064e4e4e20c9c0f0bf81e13f0057680894")

    func testReadsPixelsAndTheirSeparateAlpha() throws {
        let shape = try XCTUnwrap(PointerShape(width: 2, height: 2, hotspotX: 1, hotspotY: 0, compressed: sample))
        XCTAssertEqual([shape.width, shape.height, shape.hotspotX, shape.hotspotY], [2, 2, 1, 0])
        XCTAssertEqual(Array(shape.pixels), [0, 0, 255, 255, 128, 128, 128, 128, 0, 0, 0, 0, 255, 0, 0, 255])
    }

    func testHotspotStaysInsideTheShape() throws {
        let shape = try XCTUnwrap(PointerShape(width: 2, height: 2, hotspotX: 40, hotspotY: -1, compressed: sample))
        XCTAssertEqual([shape.hotspotX, shape.hotspotY], [1, 0])
    }

    func testRefusesDamagedOrMismatchedData() {
        XCTAssertNil(PointerShape(width: 3, height: 3, hotspotX: 0, hotspotY: 0, compressed: sample), "too short for 3×3")
        XCTAssertNil(PointerShape(width: 2, height: 2, hotspotX: 0, hotspotY: 0, compressed: Data([1, 2, 3])))
        XCTAssertNil(PointerShape(width: 2, height: 2, hotspotX: 0, hotspotY: 0, compressed: Data()))
        XCTAssertNil(PointerShape(width: 0, height: 0, hotspotX: 0, hotspotY: 0, compressed: sample))
        XCTAssertNil(PointerShape(width: 60000, height: 60000, hotspotX: 0, hotspotY: 0, compressed: sample))
    }
}
