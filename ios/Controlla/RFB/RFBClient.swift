import CommonCrypto
import ControllaRFB
import CoreGraphics
import CryptoKit
import Foundation
import Network
import VideoToolbox

/// A client for macOS's built-in Screen Sharing, speaking Apple's RFB revision 003.889.
///
/// The session asks the Mac to create a virtual display at the phone's size (Apple's
/// `SetDisplayConfiguration`, the mechanism behind its High Performance mode). macOS then moves
/// the desktop onto that display and takes its own screens offline until the session ends.
/// The picture comes back as ordinary ZRLE framebuffer updates inside Apple's encrypted record
/// layer, so nothing has to be installed on the Mac.
final class RFBClient {
    enum RFBError: LocalizedError {
        case closed
        case unsupported(String)
        case authFailed(String)
        case protocolError(String)

        var errorDescription: String? {
            switch self {
            case .closed: return "The Mac closed the Screen Sharing connection."
            case let .unsupported(s), let .authFailed(s), let .protocolError(s): return s
            }
        }
    }

    /// A virtual display mode: `pixels` is what the Mac renders, `points` the desktop's logical size.
    struct DisplayMode: Equatable {
        var pixelWidth: Int, pixelHeight: Int
        var pointWidth: Int, pointHeight: Int
        /// Ask the Mac to render the display in HDR (sent as 10-bit PQ HEVC).
        var hdr = false
    }

    /// Set once this iPhone has failed to decode the Mac's HEVC; later streams are H.264 only
    /// (8-bit, no HDR) for the rest of the app's life.
    static var hevcUnavailable = false

    struct SessionInfo {
        var name: String
        var virtualDisplay: Bool
        var highPerformance: Bool
        var observeOnly: Bool
    }

    /// News of the Mac's pointer, which is not in the picture. `moved` is where the mouse at the Mac
    /// put it, 0…1 across the display.
    enum PointerChange {
        case shape(PointerShape)
        case hidden(Bool)
        case moved(CGPoint)
    }

    // Callbacks arrive on the main queue.
    var onConnected: ((SessionInfo) -> Void)?
    var onFramebufferSize: ((CGSize) -> Void)?
    var onPointer: ((PointerChange) -> Void)?
    var onClose: ((Error?) -> Void)?
    /// The Mac's sound, one AAC-ELD unit at a time, on the media thread. Read when a stream starts.
    var onSound: ((Data) -> Void)?

    private let connection: NWConnection
    private let cond = NSCondition()
    private var inbox = Data()
    private var inboxOffset = 0
    private var closed = false
    private var userClosed = false
    private var workPending = false

    private var username = "", password = ""
    private var wrapKey = Data()

    // Record layer. Inbound state belongs to the protocol thread; outbound is guarded by sendLock.
    private var inCryptor: CCCryptorRef?
    private var inSeq: UInt32 = 0
    private var plain = Data()
    private var plainOffset = 0
    private let sendLock = NSLock()
    private var outCryptor: CCCryptorRef?
    private var outSeq: UInt32 = 0
    private var inputEnabled = false

    // What the Mac said it supports.
    private var commands = [UInt8](repeating: 0, count: 16)
    private var supportsVirtualDisplay: Bool { accepts(0x1D) }
    private var supportsScrollEvent: Bool { accepts(0x17) }

    // Framebuffer: BGRX pixels, written by the protocol thread, snapshotted by the main thread.
    private let fbLock = NSLock()
    private var fbWidth = 0, fbHeight = 0
    private var pixels: UnsafeMutablePointer<UInt32>?
    private var dirty = false

    private var zstream = z_stream()
    private var zstreamReady = false

    // Virtual display state (protocol thread, except `desiredMode`, which is guarded by `cond`).
    private var desiredMode: DisplayMode?
    private var appliedMode: DisplayMode?
    private var openingSent = false
    private var dynamicSent = false
    private var layoutsSeen = 0
    private var changeOutstanding = false
    private var changeSentAt = Date.distantPast
    private var repaintAfterUpdate = false

    // High Performance media stream (protocol thread).
    private var highPerformance = false
    private var media: MediaSession?
    private var offerOutstanding = false
    private var pendingPorts: Ports?
    private typealias Ports = (audio: UInt16, video: UInt16, hdr: Bool)
    /// Guarded by `cond`: start the stream over (same display) so it can be offered as H.264.
    private var restartStream = false
    private var latestPicture: CVPixelBuffer?
    private var lastReceive = Date()

    // Held input, released before closing (guarded by sendLock).
    private var keysHeld = Set<UInt32>()

    // Pointer state (any thread, guarded by sendLock).
    private var buttonMask: UInt8 = 0
    private var lastPointer = (x: 0, y: 0)
    private var pointerSentAt = DispatchTime.now()
    private var pointerSettling = false
    /// Shapes the Mac has sent; it names them by number when it needs them again (protocol thread).
    private var pointerShapes: [UInt32: PointerShape] = [:]

    init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
    }

    deinit {
        pixels?.deallocate()
        if zstreamReady { inflateEnd(&zstream) }
        if let inCryptor { CCCryptorRelease(inCryptor) }
        if let outCryptor { CCCryptorRelease(outCryptor) }
    }

    func connect(username: String, password: String) {
        self.username = username
        self.password = password
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self else { return }
                self.startReceiving()
                let thread = Thread { self.run() }
                thread.qualityOfService = .userInteractive
                thread.start()
            case let .failed(error), let .waiting(error):
                self?.fail(error)
            case .cancelled:
                self?.markClosed()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "rfb.net", qos: .userInteractive))
    }

    func disconnect() {
        userClosed = true
        // Let go of anything held, then close the connection cleanly so the Mac ends the session
        // (and takes down its virtual display) right away.
        sendLock.lock()
        let keys = keysHeld, mask = buttonMask, at = lastPointer
        keysHeld = []
        buttonMask = 0
        sendLock.unlock()
        for k in keys { key(k, down: false) }
        if mask != 0 { sendPointer(x: at.x, y: at.y, buttons: 0) }
        sendLock.lock()
        inputEnabled = false
        sendLock.unlock()
        media?.stop()
        connection.cancel()
        markClosed()
    }

    /// Asks for a virtual display of this size. Applied once the session is ready, and again
    /// whenever it changes (rotation, text size).
    func setDisplayMode(_ mode: DisplayMode) {
        cond.lock()
        desiredMode = mode
        workPending = true
        cond.signal()
        cond.unlock()
    }

    /// Returns a new picture (a CGImage, or a decoded CVPixelBuffer in High Performance mode) if
    /// the screen changed since the last call.
    func takeFrameIfChanged() -> Any? {
        fbLock.lock()
        if let picture = latestPicture {
            latestPicture = nil
            fbLock.unlock()
            return picture
        }
        guard dirty, !highPerformance, let pixels, fbWidth > 0, fbHeight > 0 else { fbLock.unlock(); return nil }
        dirty = false
        let w = fbWidth, h = fbHeight
        let data = Data(bytes: pixels, count: w * h * 4)
        fbLock.unlock()
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    var framebufferSize: CGSize {
        fbLock.lock(); defer { fbLock.unlock() }
        return CGSize(width: fbWidth, height: fbHeight)
    }

    // MARK: Input (any thread)

    /// `buttons` uses the standard RFB mask: 1 left, 2 middle, 4 right.
    func pointer(x: Int, y: Int, buttons: UInt8) {
        sendPointer(x: x, y: y, buttons: buttons)
        sendLock.lock()
        pointerSentAt = .now()
        let settling = pointerSettling
        pointerSettling = true
        sendLock.unlock()
        if !settling { settlePointer() }
    }

    /// The Mac checks its pointer's shape only when the pointer moves, and often before the app
    /// under it has changed the shape, so the shape for where it stops might never come. Moving it
    /// aside and back once it has rested brings it.
    private func settlePointer() {
        sendLock.lock()
        let rested = pointerSentAt + .milliseconds(150)
        sendLock.unlock()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: rested) { [weak self] in
            guard let self else { return }
            self.sendLock.lock()
            let moved = self.pointerSentAt + .milliseconds(150) > rested
            let at = self.lastPointer, mask = self.buttonMask
            if !moved { self.pointerSettling = false }
            self.sendLock.unlock()
            if moved { return self.settlePointer() }
            guard mask == 0 else { return }  // a drag held still; letting go settles it
            self.sendPointer(x: at.x >= 2 ? at.x - 2 : at.x + 2, y: at.y, buttons: 0)
            self.sendPointer(x: at.x, y: at.y, buttons: 0)
        }
    }

    private func sendPointer(x: Int, y: Int, buttons: UInt8) {
        // Apple's revision reads the mask as macOS button numbers, so middle and right swap.
        let apple = (buttons & ~0x06) | ((buttons & 0x02) << 1) | ((buttons & 0x04) >> 1)
        var w = Writer()
        w.u8(5); w.u8(apple); w.u16(UInt16(clamping: max(x, 0))); w.u16(UInt16(clamping: max(y, 0)))
        sendLock.lock()
        buttonMask = buttons
        lastPointer = (x, y)
        sendLock.unlock()
        sendInput(w.data)
    }

    /// Scrolls by a distance in the Mac's points. Positive moves the content down / right
    /// (the direction a finger drags it).
    func scroll(dx: Int, dy: Int) {
        sendLock.lock()
        let at = lastPointer, mask = buttonMask
        sendLock.unlock()
        if supportsScrollEvent {
            var w = Writer()
            w.u8(0x17); w.u8(0); w.u16(54); w.u16(1); w.u16(11)
            let axes = [Int32(dx), Int32(dy), 0]
            for a in axes { w.u16(UInt16(bitPattern: Int16(clamping: a / 10))) }
            for a in axes { w.u32(UInt32(bitPattern: Int32(clamping: Int64(a) * 65536 / 10))) }
            for a in axes { w.u32(UInt32(bitPattern: a)) }
            w.u32(0); w.u32(0); w.u32(0)  // scroll phase, momentum phase, count
            w.u32(2)                       // continuous
            w.u16(UInt16(clamping: max(at.x, 0))); w.u16(UInt16(clamping: max(at.y, 0)))
            sendInput(w.data)
        } else {
            // Fallback: wheel pulses (about 2 points each on a Mac).
            let pulses = min(abs(dy) / 4, 30)
            let bit: UInt8 = dy > 0 ? 0x08 : 0x10
            for _ in 0 ..< pulses {
                for m in [bit, 0] as [UInt8] {
                    var w = Writer()
                    w.u8(5); w.u8(m | (mask & 0x01)); w.u16(UInt16(clamping: at.x)); w.u16(UInt16(clamping: at.y))
                    sendInput(w.data)
                }
            }
        }
    }

    func key(_ keysym: UInt32, down: Bool) {
        sendLock.lock()
        if down { keysHeld.insert(keysym) } else { keysHeld.remove(keysym) }
        sendLock.unlock()
        var w = Writer()
        w.u8(4); w.u8(down ? 1 : 0); w.u16(0); w.u32(keysym)
        sendInput(w.data)
    }

    private func sendInput(_ data: Data) {
        sendLock.lock()
        let enabled = inputEnabled
        sendLock.unlock()
        if enabled { send(data) }
    }

    // MARK: Sending

    private func send(_ message: Data) {
        sendLock.lock()
        defer { sendLock.unlock() }
        var out = message
        if let outCryptor {
            out = Data()
            var rest = message[...]
            repeat {
                let body = rest.prefix(65498)
                rest = rest.dropFirst(body.count)
                let filler = (16 - (2 + body.count + 20) % 16) % 16
                var pt = Data()
                pt.append(UInt8(body.count >> 8)); pt.append(UInt8(body.count & 0xFF))
                pt.append(contentsOf: body)
                pt.append(Data(count: filler))
                pt.append(Self.integrity(seq: outSeq, pt))
                outSeq &+= 1
                guard let ct = Self.cryptUpdate(outCryptor, pt) else { return }
                out.append(UInt8(ct.count >> 8)); out.append(UInt8(ct.count & 0xFF))
                out.append(ct)
            } while !rest.isEmpty
        }
        connection.send(content: out, completion: .contentProcessed { _ in })
    }

    // MARK: Receiving

    private func startReceiving() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.cond.lock()
                self.lastReceive = Date()
                self.inbox.append(data)
                self.cond.signal()
                self.cond.unlock()
            }
            if error != nil || isComplete {
                self.markClosed()
            } else {
                self.startReceiving()
            }
        }
    }

    private func markClosed() {
        cond.lock()
        closed = true
        cond.broadcast()
        cond.unlock()
    }

    private func readRaw(_ n: Int) throws -> Data {
        cond.lock()
        defer { cond.unlock() }
        while inbox.count - inboxOffset < n {
            if closed { throw RFBError.closed }
            cond.wait()
        }
        let start = inbox.startIndex + inboxOffset
        let out = inbox.subdata(in: start ..< start + n)
        inboxOffset += n
        if inboxOffset > 1 << 20 || inboxOffset == inbox.count {
            inbox.removeSubrange(inbox.startIndex ..< inbox.startIndex + inboxOffset)
            inboxOffset = 0
        }
        return out
    }

    /// Reads `n` bytes of the RFB stream, through the record layer once it is on.
    private func read(_ n: Int) throws -> Data {
        guard inCryptor != nil else { return try readRaw(n) }
        while plain.count - plainOffset < n { try readRecord() }
        let start = plain.startIndex + plainOffset
        let out = plain.subdata(in: start ..< start + n)
        plainOffset += n
        if plainOffset == plain.count || plainOffset > 1 << 20 {
            plain.removeSubrange(plain.startIndex ..< plain.startIndex + plainOffset)
            plainOffset = 0
        }
        return out
    }

    private func readRecord() throws {
        let lenBytes = try readRaw(2)
        let len = Int(lenBytes[lenBytes.startIndex]) << 8 | Int(lenBytes[lenBytes.startIndex + 1])
        guard len >= 32, len % 16 == 0, let inCryptor else {
            throw RFBError.protocolError("Screen Sharing sent a malformed encrypted record.")
        }
        let ct = try readRaw(len)
        guard let pt = Self.cryptUpdate(inCryptor, ct), pt.count == len else {
            throw RFBError.protocolError("Could not decrypt Screen Sharing data.")
        }
        let covered = pt.prefix(len - 20)
        guard Self.integrity(seq: inSeq, covered) == pt.suffix(20) else {
            throw RFBError.protocolError("Screen Sharing data failed its integrity check.")
        }
        inSeq &+= 1
        let bodyLen = Int(pt[0]) << 8 | Int(pt[1])
        guard 2 + bodyLen <= len - 20 else { throw RFBError.protocolError("Bad record length.") }
        plain.append(pt.subdata(in: 2 ..< 2 + bodyLen))
    }

    private func u8() throws -> UInt8 { let d = try read(1); return d[d.startIndex] }
    private func u16() throws -> UInt16 { let d = try read(2); return UInt16(d[d.startIndex]) << 8 | UInt16(d[d.startIndex + 1]) }
    private func u32() throws -> UInt32 { let d = try read(4); return d.reduce(0) { $0 << 8 | UInt32($1) } }
    private func s32() throws -> Int32 { Int32(bitPattern: try u32()) }
    private func skip(_ n: Int) throws { if n > 0 { _ = try read(n) } }

    // MARK: Protocol

    private func run() {
        do {
            try handshake()
            try messageLoop()
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        media?.stop()
        connection.cancel()
        markClosed()
        let report: Error? = userClosed ? nil : error
        DispatchQueue.main.async {
            self.onClose?(report)
            self.onClose = nil
        }
    }

    private func handshake() throws {
        let version = String(data: try readRaw(12), encoding: .ascii) ?? ""
        guard version.hasPrefix("RFB ") else { throw RFBError.unsupported("This isn't a Screen Sharing server.") }
        guard version.hasPrefix("RFB 003.889") else {
            throw RFBError.unsupported("This server isn't macOS Screen Sharing (it reported \(version.trimmingCharacters(in: .whitespacesAndNewlines))).")
        }
        send(Data("RFB 003.889\n".utf8))

        let count = Int(try u8())
        if count == 0 {
            let len = Int(try u32())
            let reason = String(data: try read(min(len, 4096)), encoding: .utf8) ?? ""
            throw RFBError.unsupported(reason.isEmpty ? "The Mac refused the connection." : reason)
        }
        let types = Array(try read(count))
        guard types.contains(30) else {
            throw RFBError.unsupported("This Mac doesn't offer username and password login for Screen Sharing.")
        }
        send(Data([30]))
        try appleAuthentication()

        // On 003.889 a refusal is the result word alone.
        if try u32() != 0 {
            throw RFBError.authFailed("Invalid username or password, or this account isn't allowed to use Screen Sharing on the Mac.")
        }

        // ClientInit: shared session, ask for Apple's extended ServerInit.
        send(Data([0x81]))
        let width = Int(try u16()), height = Int(try u16())
        try skip(16) // pixel format; we set our own below
        let nameLen = Int(try u32())
        let nameField = try read(nameLen)
        var flags: UInt32 = 0
        var name = "Mac"
        if nameField.count >= 22 {
            let b = Array(nameField)
            flags = UInt32(b[2]) << 24 | UInt32(b[3]) << 16 | UInt32(b[4]) << 8 | UInt32(b[5])
            commands = Array(b[6 ..< 22])
            name = String(decoding: b[22...], as: UTF8.self)
        } else {
            name = String(decoding: nameField, as: UTF8.self)
        }
        if flags & 0x08 != 0 {
            throw RFBError.unsupported("The Mac doesn't allow its screen to be captured right now.")
        }

        // Cleartext prelude, then turn the record layer on.
        send(Self.viewerInfo())
        send(Data([0x0A, 0, 0, 1])) // SetMode: control
        send(Data([0x12, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1])) // SetEncryption 1: rekey, AES-128
        send(Data([0x12, 0, 0, 2, 0, 1, 0, 0]))             // SetEncryption 2: decrypt what we send
        try awaitRekey()

        setFramebufferSize(width: width, height: height)

        let virtual = supportsVirtualDisplay
        let metadata: [Int32] = [0, 0x44C, 0x44D, 0x44F, 0x450, 0x451, 0x453, 0x455, -223, -224]
        send(Self.setPixelFormat())
        if virtual {
            // High Performance: the Mac makes a virtual display at the size asked for and sends
            // its picture as hardware-encoded video over UDP. The first configuration is already
            // the session's own size (and dynamic), which saves a resize.
            highPerformance = true
            cond.lock()
            let first = desiredMode ?? DisplayMode(pixelWidth: 1920, pixelHeight: 1080, pointWidth: 1920, pointHeight: 1080)
            cond.unlock()
            send(Self.setDisplayConfiguration(first, dynamic: true))
            appliedMode = first
            openingSent = true
            dynamicSent = true
            changeOutstanding = true
            changeSentAt = Date()
            send(Self.setEncodings([0x3F2] + metadata + [16]))
        } else {
            send(Self.setEncodings(metadata + [16]))
            send(Self.updateRequest(incremental: false, x: 0, y: 0, w: width, h: height))
        }
        send(Self.autoFramebufferUpdate(interval: 0, width: width, height: height))

        sendLock.lock()
        inputEnabled = true
        sendLock.unlock()

        let info = SessionInfo(name: name, virtualDisplay: virtual, highPerformance: virtual, observeOnly: flags & 0x01 != 0)
        DispatchQueue.main.async { self.onConnected?(info) }
    }

    /// Apple's "Diffie-Hellman + AES" login (RFB security type 30).
    private func appleAuthentication() throws {
        let generator = BigUInt(UInt32(try u16()))
        let keyLength = Int(try u16())
        guard (64 ... 1024).contains(keyLength) else { throw RFBError.protocolError("Unexpected login key size.") }
        let prime = BigUInt(bytes: try read(keyLength))
        let serverPublic = BigUInt(bytes: try read(keyLength))

        let privateKey = BigUInt.random(bits: 512)
        let publicKey = BigUInt.modPow(generator, privateKey, prime)
        let shared = BigUInt.modPow(serverPublic, privateKey, prime)
        wrapKey = Data(Insecure.MD5.hash(data: shared.bytes(count: keyLength)))

        var credentials = Data((0 ..< 128).map { _ in UInt8.random(in: 0 ... 255) })
        let user = Array(username.utf8.prefix(63)) + [0]
        let pass = Array(password.utf8.prefix(63)) + [0]
        credentials.replaceSubrange(0 ..< user.count, with: user)
        credentials.replaceSubrange(64 ..< 64 + pass.count, with: pass)
        password = ""

        guard let encrypted = Self.aesECB(encrypt: true, key: wrapKey, data: credentials) else {
            throw RFBError.authFailed("Could not encrypt the login.")
        }
        send(encrypted + publicKey.bytes(count: keyLength))
    }

    /// Waits for the Mac's rekey (a framebuffer rectangle of encoding 0x44F) and turns on the
    /// record layer in both directions.
    private func awaitRekey() throws {
        while true {
            let type = try u8()
            switch type {
            case 0x14: // MiscStatus may arrive in the cleartext window
                try skip(1)
                try skip(Int(try u16()))
            case 0:
                try skip(1)
                let rects = Int(try u16())
                guard rects >= 1 else { continue }
                try skip(8)
                let encoding = try s32()
                guard encoding == 0x44F else {
                    throw RFBError.protocolError("Screen Sharing didn't start encryption (got encoding \(encoding)).")
                }
                let blob = try readRaw(36)
                guard let key = Self.aesECB(encrypt: false, key: wrapKey, data: blob.subdata(in: 4 ..< 20)),
                      let iv = Self.aesECB(encrypt: false, key: wrapKey, data: blob.subdata(in: 20 ..< 36)),
                      let inC = Self.makeCryptor(CCOperation(kCCDecrypt), key: key, iv: iv),
                      let outC = Self.makeCryptor(CCOperation(kCCEncrypt), key: key, iv: iv)
                else { throw RFBError.protocolError("Could not set up encryption.") }
                inCryptor = inC
                sendLock.lock()
                outCryptor = outC
                sendLock.unlock()
                return
            default:
                throw RFBError.protocolError("Unexpected Screen Sharing message \(type) during setup.")
            }
        }
    }

    private func messageLoop() throws {
        while true {
            try waitForDataOrWork()
            let type = try u8()
            switch type {
            case 0:
                try framebufferUpdate()
                afterUpdate()
            case 1: // SetColourMapEntries
                try skip(3)
                try skip(Int(try u16()) * 6)
            case 2: // Bell
                break
            case 3: // ServerCutText
                try skip(3)
                try skip(Int(try u32()))
            case 0x14: // MiscStatus: a version, then what happened
                try skip(1)
                let status = [UInt8](try read(Int(try u16())))
                if status.count >= 4, status[2] == 0, status[3] == 11 || status[3] == 12 {
                    pointerChanged(.hidden(status[3] == 11))
                }
            case 0x1F: // Pasteboard contents
                try skip(11)
                try skip(Int(try u32()))
            default:
                throw RFBError.protocolError("Screen Sharing sent a message this app doesn't understand (\(type)).")
            }
        }
    }

    /// Blocks until there is something to read or a display change to make.
    private func waitForDataOrWork() throws {
        cond.lock()
        while !closed, inbox.count == inboxOffset, plain.count == plainOffset, !workPending {
            if !cond.wait(until: Date().addingTimeInterval(1)) { break }
        }
        let isClosed = closed, hasData = inbox.count > inboxOffset, silent = Date().timeIntervalSince(lastReceive)
        workPending = false
        cond.unlock()
        if isClosed, !hasData, plain.count == plainOffset { throw RFBError.closed }
        // The Mac sends a heartbeat every ~2 s; silence this long means the path is gone.
        if silent > 15 { throw RFBError.protocolError("Lost contact with the Mac.") }
        applyDisplayChangeIfNeeded()
    }

    // MARK: Virtual display

    private func applyDisplayChangeIfNeeded() {
        guard supportsVirtualDisplay, openingSent, layoutsSeen > 0 else { return }
        if changeOutstanding {
            // A layout normally confirms a change within a second or two.
            guard Date().timeIntervalSince(changeSentAt) > 8 else { return }
            changeOutstanding = false
            send(Self.autoFramebufferUpdate(interval: 0, width: fbWidth, height: fbHeight))
            if !highPerformance { send(Self.updateRequest(incremental: false, x: 0, y: 0, w: fbWidth, h: fbHeight)) }
        }
        // One thing at a time: never change the display while an offer is unanswered.
        if highPerformance, offerOutstanding { return }
        cond.lock()
        let wanted = desiredMode
        let restart = restartStream
        restartStream = false
        cond.unlock()
        guard let wanted, wanted != appliedMode || !dynamicSent || restart else { return }
        // Arm updates for one pixel first: a full-size read racing a shrink can crash the Mac's
        // screen sharing agent.
        send(Self.autoFramebufferUpdate(interval: 0, width: 1, height: 1))
        if highPerformance {
            // A display change stops the Mac's stream; a new one is offered after the next layout.
            media?.stop()
            media = nil
            pendingPorts = nil
        }
        send(Self.setDisplayConfiguration(wanted, dynamic: true))
        send(Self.updateRequest(incremental: true, x: 0, y: 0, w: 1, h: 1))
        appliedMode = wanted
        dynamicSent = true
        changeOutstanding = true
        changeSentAt = Date()
    }

    private func afterUpdate() {
        if repaintAfterUpdate {
            repaintAfterUpdate = false
            send(Self.autoFramebufferUpdate(interval: 0, width: fbWidth, height: fbHeight))
            if !highPerformance {
                send(Self.updateRequest(incremental: false, x: 0, y: 0, w: fbWidth, h: fbHeight))
            }
            if let ports = pendingPorts, !changeOutstanding { makeOffer(ports) }
        } else if changeOutstanding {
            send(Self.updateRequest(incremental: true, x: 0, y: 0, w: 1, h: 1))
        }
        applyDisplayChangeIfNeeded()
    }

    // MARK: Framebuffer

    private func setFramebufferSize(width: Int, height: Int) {
        fbLock.lock()
        if width != fbWidth || height != fbHeight || pixels == nil {
            pixels?.deallocate()
            let count = max(width * height, 1)
            pixels = .allocate(capacity: count)
            pixels!.initialize(repeating: 0xFF00_0000, count: count)
            fbWidth = width
            fbHeight = height
            dirty = true
        }
        fbLock.unlock()
        let size = CGSize(width: width, height: height)
        DispatchQueue.main.async { self.onFramebufferSize?(size) }
    }

    private func framebufferUpdate() throws {
        try skip(1)
        let rects = Int(try u16())
        var i = 0
        while rects == 0xFFFF || i < rects {
            i += 1
            let x = Int(try u16()), y = Int(try u16()), w = Int(try u16()), h = Int(try u16())
            let encoding = try s32()
            switch encoding {
            case 0: try decodeRaw(x: x, y: y, w: w, h: h)
            case 16:
                if highPerformance {
                    try skip(Int(try u32())) // the picture comes from the media stream
                } else {
                    try decodeZRLE(x: x, y: y, w: w, h: h)
                }
            case 0x3F2:
                let body = try read(Int(try u16()))
                try mediaReply(body)
            case 0x44C: // the mouse at the Mac moved the pointer
                // On the virtual display, points and pixels are the same.
                if highPerformance, fbWidth > 1, fbHeight > 1 {
                    pointerChanged(.moved(CGPoint(x: min(Double(x) / Double(fbWidth - 1), 1),
                                                  y: min(Double(y) / Double(fbHeight - 1), 1))))
                }
            case -223: // desktop size: no payload
                break
            case -224: // LastRect
                return
            case 0x44D: // DisplayInfo
                let head = try read(10)
                try skip(Int(UInt16(head[head.startIndex + 8]) << 8 | UInt16(head[head.startIndex + 9])) * 0x1C)
            case 0x450: // pointer shape: a new one, or (empty) one sent before
                let id = try u32()
                let body = try read(Int(try u32()))
                if !body.isEmpty {
                    pointerShapes[id] = PointerShape(width: w, height: h, hotspotX: x, hotspotY: y, compressed: body)
                }
                if let shape = pointerShapes[id] { pointerChanged(.shape(shape)) }
            case 0x451:
                try displayLayout()
            case 0x453, 0x455, 0x456: // vendor keysyms, keyboard source, device info
                try skip(Int(try u16()))
            case 0x44F:
                throw RFBError.protocolError("Screen Sharing changed its encryption key mid-session.")
            default:
                throw RFBError.protocolError("Screen Sharing sent an unsupported encoding (\(encoding)).")
            }
        }
    }

    private func pointerChanged(_ change: PointerChange) {
        DispatchQueue.main.async { self.onPointer?(change) }
    }

    // MARK: Media stream

    private func mediaReply(_ body: Data) throws {
        switch MediaOffer.parseReply(body) {
        case let .ports(audio, video, hdr):
            // Offer once per port announcement, for the display the latest layout describes.
            guard !offerOutstanding else { return }
            pendingPorts = (audio, video, hdr)
            if !changeOutstanding, layoutsSeen > 0 { makeOffer((audio, video, hdr)) }
        case .answer:
            offerOutstanding = false
        case let .failure(reason):
            throw RFBError.unsupported(reason)
        case .other:
            break
        }
    }

    private func makeOffer(_ ports: Ports) {
        pendingPorts = nil
        media?.stop()
        media = nil
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return }
        let hevc = !Self.hevcUnavailable
        let offer = MediaOffer(width: fbWidth, height: fbHeight, hevc: hevc,
                               hdr: hevc && ports.hdr && appliedMode?.hdr == true)
        guard let session = MediaSession(host: host, audioPort: ports.audio, videoPort: ports.video, offer: offer) else {
            fail(RFBError.unsupported("Couldn't open the video ports (\(ports.audio), \(ports.video)). Is another Screen Sharing viewer running on this iPhone?"))
            return
        }
        session.onPicture = { [weak self] picture in
            guard let self else { return }
            self.fbLock.lock()
            self.latestPicture = picture
            self.fbLock.unlock()
        }
        session.onFailure = { [weak self] reason in self?.fail(RFBError.protocolError(reason)) }
        session.onHEVCUnavailable = { [weak self] in
            // Same display again: the Mac announces new ports, and the next offer is H.264 only.
            RFBClient.hevcUnavailable = true
            guard let self else { return }
            self.cond.lock()
            self.restartStream = true
            self.workPending = true
            self.cond.signal()
            self.cond.unlock()
        }
        session.onSound = onSound
        session.start()
        media = session
        offerOutstanding = true
        send(offer.message())
    }

    private func displayLayout() throws {
        let len = Int(try u16())
        let p = Array(try read(len))
        guard p.count >= 0x14 else { return }
        func be16(_ o: Int) -> Int { Int(p[o]) << 8 | Int(p[o + 1]) }
        let width = be16(0x06), height = be16(0x08)
        layoutsSeen += 1
        changeOutstanding = false
        if width > 0, height > 0 { setFramebufferSize(width: width, height: height) }
        // A layout drops the Mac's update arming; re-arm and repaint once this update ends.
        repaintAfterUpdate = true
    }

    /// Copies a w×h block of pixels whose top-left is at framebuffer (x, y), clipped to the framebuffer.
    private func blit(_ src: UnsafePointer<UInt32>, x: Int, y: Int, w: Int, h: Int, stride: Int) {
        fbLock.lock()
        defer { fbLock.unlock() }
        guard let pixels else { return }
        let x0 = max(x, 0), x1 = min(x + w, fbWidth)
        let y0 = max(y, 0), y1 = min(y + h, fbHeight)
        guard x0 < x1, y0 < y1 else { return }
        for row in y0 ..< y1 {
            (pixels + row * fbWidth + x0).update(from: src + (row - y) * stride + (x0 - x), count: x1 - x0)
        }
        dirty = true
    }

    private func decodeRaw(x: Int, y: Int, w: Int, h: Int) throws {
        let data = try read(w * h * 4)
        data.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: UInt32.self).baseAddress else { return }
            blit(p, x: x, y: y, w: w, h: h, stride: w)
        }
    }

    private var inflateChunk = [UInt8](repeating: 0, count: 256 * 1024)

    private func inflateAll(_ input: Data) throws -> Data {
        if !zstreamReady {
            zstream = z_stream()
            guard inflateInit_(&zstream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw RFBError.protocolError("zlib init failed")
            }
            zstreamReady = true
        }
        var output = Data()
        var input = input
        try input.withUnsafeMutableBytes { (inPtr: UnsafeMutableRawBufferPointer) in
            zstream.next_in = inPtr.bindMemory(to: Bytef.self).baseAddress
            zstream.avail_in = uInt(inPtr.count)
            repeat {
                let produced: Int = try inflateChunk.withUnsafeMutableBufferPointer { out in
                    zstream.next_out = out.baseAddress
                    zstream.avail_out = uInt(out.count)
                    let r = inflate(&zstream, Z_SYNC_FLUSH)
                    if r != Z_OK && r != Z_BUF_ERROR && r != Z_STREAM_END {
                        throw RFBError.protocolError("Corrupt compressed screen data (\(r)).")
                    }
                    return out.count - Int(zstream.avail_out)
                }
                output.append(inflateChunk, count: produced)
                if produced == 0 { break }
            } while zstream.avail_in > 0 || zstream.avail_out == 0
        }
        return output
    }

    private func decodeZRLE(x: Int, y: Int, w: Int, h: Int) throws {
        let length = Int(try u32())
        let data = try inflateAll(try read(length))
        var tile = [UInt32](repeating: 0, count: 64 * 64)
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var p = 0
            func byte() throws -> UInt8 {
                guard p < bytes.count else { throw RFBError.protocolError("Truncated ZRLE data") }
                defer { p += 1 }
                return bytes[p]
            }
            func cpixel() throws -> UInt32 {
                guard p + 3 <= bytes.count else { throw RFBError.protocolError("Truncated ZRLE data") }
                defer { p += 3 }
                return UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16 | 0xFF00_0000
            }
            func runLength() throws -> Int {
                var len = 1, b: UInt8
                repeat { b = try byte(); len += Int(b) } while b == 255
                return len
            }

            var ty = y
            while ty < y + h {
                let th = min(64, y + h - ty)
                var tx = x
                while tx < x + w {
                    let tw = min(64, x + w - tx)
                    let n = tw * th
                    let sub = try byte()
                    try tile.withUnsafeMutableBufferPointer { t in
                        switch sub {
                        case 0:
                            guard p + 3 * n <= bytes.count else { throw RFBError.protocolError("Truncated ZRLE data") }
                            for i in 0 ..< n {
                                t[i] = UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16 | 0xFF00_0000
                                p += 3
                            }
                        case 1:
                            let c = try cpixel()
                            for i in 0 ..< n { t[i] = c }
                        case 2 ... 16:
                            let size = Int(sub)
                            var palette = [UInt32]()
                            for _ in 0 ..< size { palette.append(try cpixel()) }
                            let bits = size == 2 ? 1 : (size <= 4 ? 2 : 4)
                            let mask = (1 << bits) - 1
                            for row in 0 ..< th {
                                var shift = 8, current: UInt8 = 0
                                for col in 0 ..< tw {
                                    if shift == 8 { current = try byte(); shift = 0 }
                                    shift += bits
                                    let idx = Int(current >> UInt8(8 - shift)) & mask
                                    t[row * tw + col] = palette[min(idx, size - 1)]
                                }
                            }
                        case 128:
                            var i = 0
                            while i < n {
                                let c = try cpixel()
                                let len = try runLength()
                                for _ in 0 ..< min(len, n - i) { t[i] = c; i += 1 }
                            }
                        case 130 ... 255:
                            let size = Int(sub) - 128
                            var palette = [UInt32]()
                            for _ in 0 ..< size { palette.append(try cpixel()) }
                            var i = 0
                            while i < n {
                                let b = try byte()
                                let c = palette[min(Int(b & 0x7F), size - 1)]
                                let len = b & 0x80 != 0 ? try runLength() : 1
                                for _ in 0 ..< min(len, n - i) { t[i] = c; i += 1 }
                            }
                        default:
                            throw RFBError.protocolError("Bad ZRLE subencoding \(sub)")
                        }
                        blit(t.baseAddress!, x: tx, y: ty, w: tw, h: th, stride: tw)
                    }
                    tx += 64
                }
                ty += 64
            }
        }
    }

    // MARK: Message builders

    private func accepts(_ type: Int) -> Bool {
        commands[type / 8] & UInt8(1 << (7 - type % 8)) != 0
    }

    /// ViewerInfo (0x21): who we are, as numeric versions, plus the server messages we handle.
    private static func viewerInfo() -> Data {
        var w = Writer()
        w.u8(0x21); w.u8(0); w.u16(62)
        w.u16(1)                        // application class: viewer
        w.u32(2)                        // application: Screen Sharing
        w.u32(6); w.u32(1); w.u32(0)    // application version
        w.u32(26); w.u32(6); w.u32(2)   // OS version the Mac should treat us as
        var handled = [UInt8](repeating: 0, count: 32)
        for t in [0, 2, 3, 0x14, 0x1F] { handled[t / 8] |= UInt8(1 << (7 - t % 8)) }
        w.data.append(contentsOf: handled)
        return w.data
    }

    private static func setPixelFormat() -> Data {
        var w = Writer()
        w.u8(0); w.u8(0); w.u8(0); w.u8(0)
        w.u8(32); w.u8(24); w.u8(0); w.u8(1)   // bpp, depth, little-endian, true colour
        w.u16(255); w.u16(255); w.u16(255)
        w.u8(16); w.u8(8); w.u8(0)             // BGRX in memory
        w.u8(0); w.u8(0); w.u8(0)
        return w.data
    }

    private static func setEncodings(_ list: [Int32]) -> Data {
        var w = Writer()
        w.u8(2); w.u8(0); w.u16(UInt16(list.count))
        for e in list { w.u32(UInt32(bitPattern: e)) }
        return w.data
    }

    private static func updateRequest(incremental: Bool, x: Int, y: Int, w width: Int, h height: Int) -> Data {
        var w = Writer()
        w.u8(3); w.u8(incremental ? 1 : 0)
        w.u16(UInt16(clamping: x)); w.u16(UInt16(clamping: y))
        w.u16(UInt16(clamping: max(width, 1))); w.u16(UInt16(clamping: max(height, 1)))
        return w.data
    }

    /// AutoFrameBufferUpdate (0x09): the Mac pushes changes in this rectangle as they happen.
    private static func autoFramebufferUpdate(interval: UInt32, width: Int, height: Int) -> Data {
        var w = Writer()
        w.u8(0x09); w.u8(0); w.u16(1)
        w.u32(interval)
        w.u16(0); w.u16(0); w.u16(UInt16(clamping: max(width, 1))); w.u16(UInt16(clamping: max(height, 1)))
        return w.data
    }

    /// SetDisplayConfiguration (0x1D): one virtual display whose first mode is `mode`, followed by
    /// the fixed mode table Apple's viewer sends. The largest mode sets the display's ceiling.
    static func setDisplayConfiguration(_ mode: DisplayMode, dynamic: Bool) -> Data {
        let presets: [DisplayMode] = [
            DisplayMode(pixelWidth: 2880, pixelHeight: 1800, pointWidth: 1440, pointHeight: 900),
            DisplayMode(pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080),
            DisplayMode(pixelWidth: 2880, pixelHeight: 1620, pointWidth: 1440, pointHeight: 810),
            DisplayMode(pixelWidth: 2624, pixelHeight: 1696, pointWidth: 1312, pointHeight: 848),
        ]
        let modes = [mode] + presets
        let maxW = modes.map(\.pixelWidth).max()!, maxH = modes.map(\.pixelHeight).max()!
        let mmPerPixel = 25.4 / 264.0

        var d = Writer()
        let descriptorLength = 0x9C + modes.count * 0x1C
        d.u16(UInt16(descriptorLength))
        var name = Array("Screen Sharing Virtual Display".utf8)
        name += [UInt8](repeating: 0, count: 120 - name.count)
        d.data.append(contentsOf: name)
        d.u32(dynamic ? 1 : 0)          // display flags: dynamic resolution
        d.u32(0)                        // display type
        d.u32(Float(Double(maxW) * mmPerPixel).bitPattern)
        d.u32(Float(Double(maxH) * mmPerPixel).bitPattern)
        d.u32(UInt32(maxW)); d.u32(UInt32(maxH))
        d.u16(0); d.u16(0)              // current and preferred mode
        d.u32(7)                        // rotations
        d.u16(UInt16(modes.count))
        for m in modes {
            d.u32(UInt32(m.pixelWidth)); d.u32(UInt32(m.pixelHeight))
            d.u32(UInt32(m.pointWidth)); d.u32(UInt32(m.pointHeight))
            d.u64(Double(60).bitPattern)  // refresh rate
            d.u32(mode.hdr ? 1 : 0)       // mode flags: HDR
        }

        var body = Writer()
        body.u16(1)   // version
        body.u16(1)   // display count
        body.u32(0)   // flags
        body.data.append(d.data)

        var w = Writer()
        w.u8(0x1D); w.u8(0); w.u16(UInt16(body.data.count))
        w.data.append(body.data)
        return w.data
    }

    // MARK: Crypto helpers

    private static func integrity(seq: UInt32, _ covered: Data) -> Data {
        var h = Insecure.SHA1()
        h.update(data: Data([UInt8(seq >> 24), UInt8(seq >> 16 & 0xFF), UInt8(seq >> 8 & 0xFF), UInt8(seq & 0xFF)]))
        h.update(data: covered)
        return Data(h.finalize())
    }

    private static func makeCryptor(_ op: CCOperation, key: Data, iv: Data) -> CCCryptorRef? {
        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { k in
            iv.withUnsafeBytes { i in
                CCCryptorCreate(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(0), k.baseAddress, key.count, i.baseAddress, &ref)
            }
        }
        return status == kCCSuccess ? ref : nil
    }

    /// AES-CBC without padding; the cryptor carries the chaining state from call to call.
    private static func cryptUpdate(_ cryptor: CCCryptorRef, _ data: Data) -> Data? {
        var out = Data(count: data.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                CCCryptorUpdate(cryptor, d.baseAddress, data.count, o.baseAddress, data.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == data.count else { return nil }
        return out
    }

    private static func aesECB(encrypt: Bool, key: Data, data: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                            k.baseAddress, kCCKeySizeAES128, nil, d.baseAddress, data.count,
                            o.baseAddress, outCount, &moved)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(moved)
    }
}

/// Big-endian writer for RFB client messages.
struct Writer {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
    mutating func u32(_ v: UInt32) { for s in stride(from: 24, through: 0, by: -8) { data.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func u64(_ v: UInt64) { for s in stride(from: 56, through: 0, by: -8) { data.append(UInt8((v >> UInt64(s)) & 0xFF)) } }
}
