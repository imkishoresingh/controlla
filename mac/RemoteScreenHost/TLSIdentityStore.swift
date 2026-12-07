import Foundation
import RemoteScreenKit
import Security

/// Creates (once) and loads the host's self-signed TLS identity.
enum TLSIdentityStore {
    private static let passphrase = "remotescreen-local"

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("RemoteScreenHost", isDirectory: true)
    }

    private static var p12URL: URL { directory.appendingPathComponent("identity.p12") }

    static func loadOrCreate() throws -> (identity: SecIdentity, fingerprint: String) {
        if !FileManager.default.fileExists(atPath: p12URL.path) {
            try generate()
        }
        let data = try Data(contentsOf: p12URL)
        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
            kSecImportToMemoryOnly as String: true,
        ]
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String]
        else {
            throw NSError(domain: "TLSIdentityStore", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Could not import TLS identity (\(status))"])
        }
        let identity = identityRef as! SecIdentity
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        let fingerprint = cert.map(CertificateFingerprint.of) ?? "unknown"
        return (identity, fingerprint)
    }

    /// Generates an RSA-2048 self-signed certificate with the system's LibreSSL.
    private static func generate() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = directory.appendingPathComponent("key.pem")
        let cert = directory.appendingPathComponent("cert.pem")
        defer {
            try? fm.removeItem(at: key)
            try? fm.removeItem(at: cert)
        }
        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650",
                 "-subj", "/CN=RemoteScreen Host", "-keyout", key.path, "-out", cert.path])
        try run(["pkcs12", "-export", "-inkey", key.path, "-in", cert.path, "-out", p12URL.path,
                 "-passout", "pass:\(passphrase)",
                 "-certpbe", "PBE-SHA1-3DES", "-keypbe", "PBE-SHA1-3DES", "-macalg", "sha1"])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
    }

    private static func run(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "TLSIdentityStore", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "openssl failed: \(msg)"])
        }
    }

    /// Deletes the identity so a new one is generated (clients will need to re-trust).
    static func reset() {
        try? FileManager.default.removeItem(at: p12URL)
    }
}
