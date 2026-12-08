import ControllaKit
import CoreMedia
import Foundation
import Network
import Security
import UIKit
import VideoToolbox

/// Extend mode: a session with Controlla Helper on the Mac, which adds the phone as an extra display
/// and streams just that display. Same surface `ConnectionManager` uses from `RFBClient`.
final class HelperClient {
    enum HelperError: LocalizedError {
        case authFailed(String)
        case unreachable
        case identityChanged
        case closed(String?)

        var errorDescription: String? {
            switch self {
            case let .authFailed(reason): return reason
            case .unreachable: return "Controlla Helper isn't running on this Mac. Install and open it to use Extend."
            case .identityChanged: return "This Mac's Controlla Helper has a different identity than last time. If you reinstalled it, forget the Mac and add it again."
            case let .closed(reason): return reason ?? "The connection was closed."
            }
        }
    }

    /// Main thread.
    var onConnected: ((String) -> Void)?
    var onClose: ((Error?) -> Void)?
    var onFramebufferSize: ((CGSize) -> Void)?
    var onNotice: ((String) -> Void)?

    private let queue = DispatchQueue(label: "helper.client", qos: .userInteractive)
    private let channel: MessageChannel
    private let pinKey: String
    private var authenticated = false
    private var everReady = false
    private var identityMismatch = false
    private var closed = false
    private var credentials: (String, String)?
    private var pendingDisplay: Message?
    private var hostName = ""

    private let decoder = StreamDecoder()
    private let lock = NSLock()
    private var size = CGSize.zero

    /// The helper for the Mac behind a Screen Sharing endpoint: the same Bonjour name under
    /// `_controlla._tcp`, or the same address on the helper's port.
    static func endpoint(for screenSharing: NWEndpoint) -> NWEndpoint? {
        switch screenSharing {
        case let .service(name, _, domain, _):
            return .service(name: name, type: Controlla.serviceType, domain: domain, interface: nil)
        case let .hostPort(host, _):
            return .hostPort(host: host, port: NWEndpoint.Port(rawValue: Controlla.defaultPort)!)
        default:
            return nil
        }
    }

    init(endpoint: NWEndpoint, hostID: String) {
        let pinKey = "helperPin:\(hostID)"
        self.pinKey = pinKey
        deviceName = UIDevice.current.name
        let flag = MismatchFlag()
        let params = NWParameters.controllaTLS { options in
            // Trust on first use: the helper's self-signed certificate is remembered per Mac, and a
            // different one later is refused.
            sec_protocol_options_set_verify_block(options, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                    complete(false); return
                }
                let fingerprint = CertificateFingerprint.of(leaf)
                if let pinned = UserDefaults.standard.string(forKey: pinKey) {
                    if pinned != fingerprint { flag.set() }
                    complete(pinned == fingerprint)
                } else {
                    UserDefaults.standard.set(fingerprint, forKey: pinKey)
                    complete(true)
                }
            }, DispatchQueue.global(qos: .userInitiated))
        }
        mismatch = flag
        channel = MessageChannel(connection: NWConnection(to: endpoint, using: params), queue: queue)
        decoder.onKeyframeNeeded = { [weak self] in self?.channel.send(.requestKeyframe) }
    }

    private let mismatch: MismatchFlag
    private let deviceName: String

    func connect(username: String, password: String) {
        queue.async {
            self.credentials = (username, password)
            self.channel.onReady = { [weak self] in
                guard let self else { return }
                self.everReady = true
                self.channel.send(.hello(version: Controlla.protocolVersion, deviceName: self.deviceName, supportsHEVC: false))
                self.channel.send(.authRequest(username: username, password: password))
            }
            self.channel.onMessage = { [weak self] m in self?.handle(m) }
            self.channel.onClose = { [weak self] reason in self?.finish(reason) }
            self.channel.start()
            // A Mac without the helper never answers on Bonjour; give up rather than wait forever.
            self.queue.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, !self.everReady, !self.closed else { return }
                self.channel.connection.cancel()
                self.finish(nil)
            }
        }
    }

    func disconnect() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.channel.onClose = nil
            self.channel.close(reason: "Disconnected")
            self.decoder.reset()
        }
    }

    /// Asks for (or resizes / moves) the phone display. Held until login succeeds.
    func setDisplay(widthPx: Int, heightPx: Int, arrangement: Arrangement) {
        let orientation: Orientation = widthPx > heightPx ? .landscape : .portrait
        // Scale 1: one Mac point per pixel, the same sizing Mirror gets from Screen Sharing. macOS
        // won't run phone-sized desktops at 2× (it silently swaps in another mode), which made
        // the text sizes go backwards.
        let m = Message.displayRequest(widthPx: UInt32(widthPx), heightPx: UInt32(heightPx), scale: 1,
                                       orientation: orientation, arrangement: arrangement)
        queue.async {
            if self.authenticated { self.channel.send(m) } else { self.pendingDisplay = m }
        }
    }

    /// Input, already in the protocol's normalized form.
    func send(_ message: Message) {
        queue.async {
            guard self.authenticated else { return }
            self.channel.send(message)
        }
    }

    var framebufferSize: CGSize {
        lock.lock(); defer { lock.unlock() }
        return size
    }

    func takeFrameIfChanged() -> CVPixelBuffer? { decoder.takePicture() }

    // MARK: Messages (client queue)

    private func handle(_ message: Message) {
        switch message {
        case let .hello(_, name, _):
            hostName = name
        case let .authResult(ok, reason):
            if ok {
                authenticated = true
                let name = hostName
                DispatchQueue.main.async { self.onConnected?(name) }
                if let m = pendingDisplay { channel.send(m); pendingDisplay = nil }
            } else {
                closed = true
                channel.onClose = nil
                channel.connection.cancel()
                DispatchQueue.main.async { self.onClose?(HelperError.authFailed(reason)) }
            }
        case let .notice(text):
            DispatchQueue.main.async { self.onNotice?(text) }
        case let .videoConfig(width, height, codec, sets):
            guard codec == .h264 else { return }
            decoder.configure(parameterSets: sets)
            let newSize = CGSize(width: Int(width), height: Int(height))
            lock.lock(); size = newSize; lock.unlock()
            DispatchQueue.main.async { self.onFramebufferSize?(newSize) }
        case let .videoFrame(_, keyframe, data):
            decoder.decode(data, keyframe: keyframe)
        case let .ping(ts):
            channel.send(.pong(ts))
        case let .bye(reason):
            finish(reason)
        default:
            break
        }
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        decoder.reset()
        let error: Error
        if mismatch.isSet {
            error = HelperError.identityChanged
        } else if !everReady {
            error = HelperError.unreachable
        } else {
            error = HelperError.closed(reason)
        }
        DispatchQueue.main.async { self.onClose?(error) }
    }
}

private final class MismatchFlag {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Decodes the helper's H.264 (AVCC frames plus SPS/PPS) in hardware and keeps the newest picture.
final class StreamDecoder {
    /// Called on the client queue when the stream can't continue without a keyframe.
    var onKeyframeNeeded: (() -> Void)?

    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private let lock = NSLock()
    private var latest: CVPixelBuffer?

    func configure(parameterSets sets: [Data]) {
        invalidate()
        guard sets.count >= 2 else { return }
        let bytes = sets.map { [UInt8]($0) }
        var description: CMFormatDescription?
        let status: OSStatus = bytes[0].withUnsafeBufferPointer { sps in
            bytes[1].withUnsafeBufferPointer { pps in
                let pointers = [sps.baseAddress!, pps.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { return }
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description,
                                           decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                                           outputCallback: nil, decompressionSessionOut: &created) == noErr,
              let created else { return }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        format = description
        waitingForKeyframe = true
    }

    func decode(_ avcc: Data, keyframe: Bool) {
        if waitingForKeyframe && !keyframe { return }
        guard let session, let format, let sample = Self.sample(avcc, format: format) else {
            onKeyframeNeeded?()
            return
        }
        waitingForKeyframe = false
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            if status == noErr, let image {
                self.lock.lock(); self.latest = image; self.lock.unlock()
            }
        }
        if status != noErr {
            waitingForKeyframe = true
            onKeyframeNeeded?()
        }
    }

    func takePicture() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        let p = latest
        latest = nil
        return p
    }

    func reset() {
        invalidate()
        lock.lock(); latest = nil; lock.unlock()
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    private static func sample(_ avcc: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }
}
