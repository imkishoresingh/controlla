import ControllaRFB
import CryptoKit
import XCTest

/// The Diffie-Hellman step of the login. The expected values were worked out with Python's integers.
final class LoginMathsTests: XCTestCase {
    /// RFC 3526's 4096-bit prime: the size of prime a Mac sends.
    static let prime = Data(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED\
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
        83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B\
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510\
        15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7\
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C\
        BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7\
        88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8DBBBC2DB04DE8EF92E8EFC141FBECAA6\
        287C59474E6BC05D99B2964FA090C3A2233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9\
        93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF
        """)
    let exponent = BigUInt(bytes: Data(hex: """
        8dfb269ba58c292647b4396642bba85aa242a23703ba25bdf0473d03302aa4933f5ca14d650ad36b8cefe7f0e7dc2bf5\
        840fac55d696e82678515337d1c1646f
        """))

    func testKnownAnswersAndSpeed() {
        let prime = BigUInt(bytes: Self.prime)
        let start = Date()
        let publicKey = BigUInt.modPow(BigUInt(5), exponent, prime)
        let shared = BigUInt.modPow(publicKey, exponent, prime)
        let seconds = Date().timeIntervalSince(start)

        XCTAssertEqual(sha256(publicKey.bytes(count: 512)), "c3f5cac8b20b22f92591db7457328320a8286dd259f52ab82ff20dc097859d19")
        XCTAssertEqual(sha256(shared.bytes(count: 512)), "f65709914cac0a7f6eb79286b0be56f2d3a2daf7d12e0b6e913338f24240e2a3")
        // About 0.03 s when optimised and 4 s when not. A login on a phone waits for exactly this.
        XCTAssertLessThan(seconds, 1, "ControllaRFB is no longer compiled with -O (see Package.swift)")
    }

    func testBytesRoundTrip() {
        let bytes = Data([0, 0, 1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(BigUInt(bytes: bytes).bytes(count: 9), bytes)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension Data {
    init(hex: String) {
        let digits = Array(hex)
        self.init(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0 ... $0 + 1]), radix: 16)! })
    }
}
