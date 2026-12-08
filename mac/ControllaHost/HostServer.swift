import CoreGraphics
import Foundation
import Network
import ControllaKit

/// TLS listener for Extend mode: the iPhone gets an extra display beside the Mac's own screens,
/// which this helper creates, captures, encodes and streams, and the phone's input is posted
/// onto it here. Mirror mode doesn't use the helper; it goes through macOS Screen Sharing.
final class HostServer {
    let queue = DispatchQueue(label: "rs.helper", qos: .userInitiated)
    let displays: VirtualDisplayManager

    private var listener: NWListener?
    private let identity: SecIdentity
    private var session: ClientSession?
    private var failures: [String: (count: Int, lockedUntil: Date?)] = [:]
    var requireConsoleUser = true

    init(identity: SecIdentity, displays: VirtualDisplayManager) {
        self.identity = identity
        self.displays = displays
    }

    func start() throws {
        let params = NWParameters.controllaTLS { options in
            sec_protocol_options_set_local_identity(options, sec_identity_create(self.identity)!)
        }
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Controlla.defaultPort)!)
        // Advertised under the Mac's name, the same name Screen Sharing uses, so the phone can pair them up.
        listener.service = NWListener.Service(type: Controlla.serviceType)
        listener.stateUpdateHandler = { state in NSLog("[Helper] listener: \(state)") }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection) {
        let host = Self.hostString(connection.endpoint)
        let channel = MessageChannel(connection: connection, queue: queue)

        if let entry = failures[host], let until = entry.lockedUntil, until > Date() {
            channel.onReady = { channel.close(reason: "Too many failed attempts. Try again in a minute.") }
            channel.start()
            return
        }
        // A new phone connection replaces the previous one (e.g. after the app was backgrounded).
        session?.end(reason: "Replaced by a new connection")
        let s = ClientSession(channel: channel, remoteHost: host, server: self)
        session = s
        s.start()
    }

    func recordAuthFailure(host: String) {
        var entry = failures[host] ?? (0, nil)
        entry.count += 1
        if entry.count >= 5 { entry = (0, Date().addingTimeInterval(60)) }
        failures[host] = entry
    }

    func recordAuthSuccess(host: String) { failures[host] = nil }

    func sessionDidEnd(_ s: ClientSession) {
        guard session === s else { return }
        session = nil
        DispatchQueue.main.async { self.displays.destroy() }
    }

    /// Called when displays are rearranged so the phone can re-crop.
    func displaysChanged() {
        queue.async { self.session?.sendLayout() }
    }

    private static func hostString(_ endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint { return "\(host)" }
        return "\(endpoint)"
    }
}

/// One connected phone.
final class ClientSession {
    let channel: MessageChannel
    let remoteHost: String
    private unowned let server: HostServer
    private var queue: DispatchQueue { server.queue }

    private var authenticated = false
    private var authInFlight = false
    private var ended = false
    private var hasDisplay = false
    private var warnedAboutAccessibility = false

    private lazy var streamer = ScreenStreamer(
        send: { [channel] in channel.send($0) },
        // More than a couple of frames still queued means the link is slow: skip until it drains.
        canSendFrame: { [channel] in channel.pendingSends <= 2 }
    )
    /// Used on the main queue only.
    private let injector = InputInjector()

    init(channel: MessageChannel, remoteHost: String, server: HostServer) {
        self.channel = channel
        self.remoteHost = remoteHost
        self.server = server
    }

    func start() {
        channel.onReady = { [weak self] in
            self?.channel.send(.hello(version: Controlla.protocolVersion, deviceName: Host.current().localizedName ?? "Mac", supportsHEVC: false))
        }
        channel.onMessage = { [weak self] m in self?.handle(m) }
        channel.onClose = { [weak self] _ in self?.cleanup() }
        channel.start()
    }

    func end(reason: String) {
        channel.close(reason: reason)
        cleanup()
    }

    private func cleanup() {
        guard !ended else { return }
        ended = true
        streamer.stop()
        let injector = injector
        DispatchQueue.main.async { injector.setDisplay(nil) }
        server.sessionDidEnd(self)
    }

    private func handle(_ message: Message) {
        switch message {
        case let .authRequest(user, pass):
            authenticate(user: user, password: pass)
        case let .ping(ts):
            channel.send(.pong(ts))
        case .bye:
            end(reason: "Bye")
        case let .displayRequest(w, h, scale, _, arrangement):
            guard authenticated else { return }
            configureDisplay(width: Int(w), height: Int(h), scale: Int(scale), arrangement: arrangement)
        case .requestKeyframe:
            guard authenticated else { return }
            streamer.requestKeyframe()
        case .pointer, .scroll, .key, .text:
            guard authenticated, hasDisplay else { return }
            let injector = injector
            DispatchQueue.main.async { injector.handle(message) }
        default:
            break
        }
    }

    private func authenticate(user: String, password: String) {
        guard !authenticated, !authInFlight else { return }
        authInFlight = true
        let requireConsole = server.requireConsoleUser
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Authenticator.verify(username: user, password: password, requireConsoleUser: requireConsole)
            self.queue.async {
                self.authInFlight = false
                guard !self.ended else { return }
                switch result {
                case let .success(shortName):
                    self.authenticated = true
                    self.server.recordAuthSuccess(host: self.remoteHost)
                    self.channel.send(.authResult(ok: true, reason: "Welcome, \(shortName)"))
                case let .failure(reason):
                    self.server.recordAuthFailure(host: self.remoteHost)
                    self.queue.asyncAfter(deadline: .now() + 1) {
                        self.channel.send(.authResult(ok: false, reason: reason))
                    }
                }
            }
        }
    }

    private func configureDisplay(width: Int, height: Int, scale: Int, arrangement: Arrangement) {
        let displays = server.displays
        DispatchQueue.main.async {
            guard !self.ended else { return }
            guard let id = displays.configure(widthPx: width, heightPx: height, scale: scale, arrangement: arrangement),
                  let g = displays.geometry else {
                self.channel.send(.notice("The Mac could not create a phone-sized display."))
                return
            }
            self.injector.setDisplay(id)
            let trusted = InputInjector.ensureTrusted()
            // Give the window server a moment to settle the new mode / arrangement.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.queue.async {
                    guard !self.ended else { return }
                    self.hasDisplay = true
                    self.streamer.start(displayID: id, width: g.pixelWidth, height: g.pixelHeight)
                    if !trusted, !self.warnedAboutAccessibility {
                        self.warnedAboutAccessibility = true
                        self.channel.send(.notice("To control the Mac from the phone, allow Controlla Helper in System Settings › Privacy & Security › Accessibility."))
                    }
                }
            }
        }
    }

    /// Sends the phone display's rectangle within the union of all displays.
    func sendLayout() {
        guard hasDisplay, !ended else { return }
        let layout: Message? = DispatchQueue.main.sync {
            guard let id = server.displays.displayID else { return nil }
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            CGGetActiveDisplayList(16, &ids, &count)
            let active = ids.prefix(Int(count))
            let union = active.map { CGDisplayBounds($0) }.reduce(CGRect.null) { $0.union($1) }
            // Screen Sharing's framebuffer is the union of displays at the highest backing scale.
            let scale = active.map { id -> CGFloat in
                guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 1 }
                return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
            }.max() ?? 1
            let b = CGDisplayBounds(id)
            return .displayLayout(x: Float((b.minX - union.minX) * scale), y: Float((b.minY - union.minY) * scale),
                                  width: Float(b.width * scale), height: Float(b.height * scale),
                                  unionWidth: Float(union.width * scale), unionHeight: Float(union.height * scale))
        }
        if let layout {
            NSLog("[Helper] layout \(layout)")
            channel.send(layout)
        }
    }
}
