import CryptoKit
import Foundation
import Network
import Security

/// Wraps an `NWConnection` and turns it into a stream of `Message`s.
/// All callbacks are delivered on `queue`.
public final class MessageChannel {
    public let connection: NWConnection
    public let queue: DispatchQueue

    public var onReady: (() -> Void)?
    public var onMessage: ((Message) -> Void)?
    /// Called once when the channel closes, with an error description if it failed.
    public var onClose: ((String?) -> Void)?

    private var parser = FrameParser()
    private var closed = false
    private let lock = NSLock()
    private var _pendingSends = 0

    /// Number of frames handed to the network stack that have not finished sending yet.
    public var pendingSends: Int {
        lock.lock(); defer { lock.unlock() }
        return _pendingSends
    }

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.receive()
            case let .failed(error):
                self.finish(error.localizedDescription)
            case let .waiting(error):
                // For outgoing connections "waiting" usually means unreachable / refused.
                self.finish(error.localizedDescription)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ message: Message) {
        let frame = message.encodeFrame()
        lock.lock(); _pendingSends += 1; lock.unlock()
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.lock(); self._pendingSends -= 1; self.lock.unlock()
            if let error { self.queue.async { self.finish(error.localizedDescription) } }
        })
    }

    public func close(reason: String? = nil) {
        if let reason, !closed { send(.bye(reason)) }
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                do {
                    let messages = try self.parser.append(data)
                    for m in messages { self.onMessage?(m) }
                } catch {
                    self.finish("Protocol error: \(error)")
                    self.connection.cancel()
                    return
                }
            }
            if let error {
                self.finish(error.localizedDescription)
            } else if isComplete {
                self.finish(nil)
                self.connection.cancel()
            } else {
                self.receive()
            }
        }
    }

    private func finish(_ error: String?) {
        guard !closed else { return }
        closed = true
        onClose?(error)
        onClose = nil
        onMessage = nil
    }
}

public enum CertificateFingerprint {
    /// SHA-256 over the DER encoding, formatted as colon-separated uppercase hex.
    public static func of(_ certificate: SecCertificate) -> String {
        format(SecCertificateCopyData(certificate) as Data)
    }

    public static func format(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Short human-friendly form (first 8 bytes) for display.
    public static func short(_ fingerprint: String) -> String {
        fingerprint.split(separator: ":").prefix(8).joined(separator: ":")
    }
}

public extension NWParameters {
    /// TCP + TLS parameters with low-latency TCP options.
    static func controllaTLS(configure: (sec_protocol_options_t) -> Void) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        configure(tls.securityProtocolOptions)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        // Leave `includePeerToPeer` off: with it, the helper's advertising kept the Mac's peer-to-peer
        // radio on all day, and everything on the Mac's Wi-Fi stalled for about 65 ms twice a second.
        return NWParameters(tls: tls, tcp: tcp)
    }
}

public enum Clock {
    public static func nowMicros() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1000)
    }
}
