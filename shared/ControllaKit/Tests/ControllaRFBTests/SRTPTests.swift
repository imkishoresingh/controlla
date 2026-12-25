import ControllaRFB
import XCTest

/// Packets protected by a separate implementation (Python and OpenSSL, checked against RFC 3711).
final class SRTPTests: XCTestCase {
    let master = Data(1 ... 46)
    let body = Data(hex: "54686520717569636b2062726f776e20666f78206a756d7073206f76657220746865206c617a7920646f672c2074776963653a2030313233343536373839")
    /// Sequence number 65535, then 0, by which time the rollover counter is 1.
    let packets = [
        Data(hex: "80e4ffff00015f90cafebabe09539e78684fcd3d07b26292bcd58f2856c9d58d44414c0b7eb79de5b682680355e3de5d3fde6f9c7c39d6fd33556de75f980f0f33b43332ad2b18d794048969358e8ee99ff366ed"),
        Data(hex: "80e4000000015f90cafebabe3c3d278285969eb4885b18475cc935fa65886c03f89c21d6a46b0093b12e9d606dc4741bae182e21153ea701adb491fe08985167a659ed3cf5569d9197a725e183f652677789357e"),
    ]

    func testDecryptsAcrossTheSequenceNumbersWrap() throws {
        let context = try XCTUnwrap(SRTPContext(master: master))
        for packet in packets {
            let plain = try XCTUnwrap(context.unprotectRTP(packet))
            XCTAssertEqual(plain.prefix(12), packet.prefix(12))
            XCTAssertEqual(Data(plain.dropFirst(12)), body)
        }
    }

    func testLateAndRepeatedPacketsStillDecrypt() throws {
        // PacketOrder can only sort out what gets through here.
        let context = try XCTUnwrap(SRTPContext(master: master))
        for i in [0, 1, 0] { XCTAssertNotNil(context.unprotectRTP(packets[i])) }
    }

    func testRefusesATamperedPacket() throws {
        let context = try XCTUnwrap(SRTPContext(master: master))
        var packet = packets[0]
        packet[20] ^= 1
        XCTAssertNil(context.unprotectRTP(packet))
        XCTAssertNil(context.unprotectRTP(Data(packets[0].prefix(15))))
    }
}
