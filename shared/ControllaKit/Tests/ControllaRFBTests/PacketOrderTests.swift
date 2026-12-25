import ControllaRFB
import XCTest

final class PacketOrderTests: XCTestCase {
    private var order = PacketOrder<UInt16>()

    /// Adds packets (named by their sequence numbers) and returns what comes out at that time.
    private func arrive(_ seqs: [UInt16], at now: TimeInterval) -> [UInt16] {
        for s in seqs { order.add(s, seq: s, at: now) }
        return out(at: now).map(\.0)
    }

    private func out(at now: TimeInterval) -> [(UInt16, Int)] {
        var result: [(UInt16, Int)] = []
        while let (packet, lost) = order.take(at: now) { result.append((packet, lost)) }
        return result
    }

    /// Past the wait at the start of a stream.
    private func begin(at seq: UInt16) {
        XCTAssertEqual(arrive([seq], at: 0), [])
        XCTAssertEqual(out(at: 0.008).map(\.0), [seq])
    }

    func testPacketsInOrderAreNeverDelayed() {
        begin(at: 10)
        for s in UInt16(11) ... 200 {
            XCTAssertEqual(arrive([s], at: 0.01), [s])
            XCTAssertNil(order.deadline)
        }
    }

    func testAStreamStartsWithItsLowestPacket() {
        XCTAssertEqual(arrive([102, 100], at: 5), [])
        XCTAssertEqual(try XCTUnwrap(order.deadline), 5.008, accuracy: 1e-9)
        XCTAssertEqual(arrive([101], at: 5.004), [])
        XCTAssertEqual(arrive([], at: 5.008), [100, 101, 102])
    }

    func testSwappedPacketsComeOutInOrderWithNothingLost() {
        begin(at: 1)
        XCTAssertEqual(arrive([3, 4], at: 1), [])
        order.add(2, seq: 2, at: 1.01)
        let all = out(at: 1.01)
        XCTAssertEqual(all.map(\.0), [2, 3, 4])
        XCTAssertEqual(all.map(\.1), [0, 0, 0])
        XCTAssertNil(order.deadline)
    }

    func testAMissingPacketCountsAsLostAfterTheWait() {
        begin(at: 1)
        XCTAssertEqual(arrive([4, 5], at: 1), [])
        XCTAssertEqual(try XCTUnwrap(order.deadline), 1.015, accuracy: 1e-9)
        XCTAssertEqual(arrive([], at: 1.014), [])
        let all = out(at: 1.015)
        XCTAssertEqual(all.map(\.0), [4, 5])
        XCTAssertEqual(all.map(\.1), [2, 0], "2 and 3 were lost, just before 4")
        // Too late now: handing them on would put the picture together wrongly.
        XCTAssertEqual(arrive([2, 3], at: 1.016), [])
        XCTAssertEqual(arrive([6], at: 1.017), [6])
    }

    func testEachGapGetsItsOwnWait() {
        begin(at: 1)
        XCTAssertEqual(arrive([3], at: 1.000), [])
        XCTAssertEqual(arrive([5], at: 1.010), [])
        XCTAssertEqual(arrive([], at: 1.015), [3])
        XCTAssertEqual(try XCTUnwrap(order.deadline), 1.025, accuracy: 1e-9)
        XCTAssertEqual(arrive([4], at: 1.020), [4, 5])
    }

    func testSequenceNumbersWrapAround() {
        begin(at: 65534)
        XCTAssertEqual(arrive([0, 65535], at: 1), [65535, 0])
        XCTAssertEqual(arrive([2, 1], at: 1), [1, 2])
    }

    func testRepeatsAreDropped() {
        begin(at: 1)
        XCTAssertEqual(arrive([3, 3], at: 1), [])
        XCTAssertEqual(arrive([2, 2, 1], at: 1), [2, 3])
    }

    func testAFullBufferStopsWaiting() {
        order = PacketOrder(capacity: 3)
        begin(at: 1)
        XCTAssertEqual(arrive([3, 4, 5], at: 1), [])
        XCTAssertEqual(arrive([6], at: 1), [3, 4, 5, 6])
    }

    func testResetStartsANewStream() {
        begin(at: 500)
        order.reset()
        XCTAssertNil(order.deadline)
        XCTAssertEqual(arrive([7], at: 2), [])
        XCTAssertEqual(arrive([], at: 2.008), [7])
    }

    /// A keyframe's burst, every packet up to eight places out of order.
    func testAShuffledBurstComesOutWhole() {
        begin(at: 0)
        var generator = SystemRandomNumberGenerator()
        let burst = (UInt16(1) ... 600).map { ($0, Int($0) + Int.random(in: 0 ... 8, using: &generator)) }
            .sorted { $0.1 < $1.1 }.map(\.0)
        var received: [UInt16] = []
        for (i, s) in burst.enumerated() { received += arrive([s], at: 1 + Double(i) * 0.00003) }
        XCTAssertEqual(received, Array(1 ... 600))
    }
}
