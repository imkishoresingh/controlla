import Foundation
import Network
import ControllaKit
import Security
import UIKit

/// Drives one Screen Sharing session with a Mac: login, picture and input.
final class ConnectionManager: ObservableObject {
    enum Phase: Equatable {
        case idle
        case login(error: String?)
        case authenticating
        case connected
        case failed(String)
    }

    /// How many Mac pixels each iPhone point gets: higher means more room and smaller text.
    static let textScales: [(label: String, value: Double)] = [
        ("Larger Text", 1.5), ("Default", 2.0), ("More Space", 2.5),
    ]

    @Published private(set) var phase: Phase = .idle {
        // A mode switch is over once the new session is up, has failed or has been closed.
        didSet {
            if phase != .authenticating, isSwitching { isSwitching = false }
            // Don't let the iPhone auto-lock while it's connected (or reconnecting) to a Mac.
            UIApplication.shared.isIdleTimerDisabled = phase == .connected || phase == .authenticating
        }
    }
    @Published private(set) var host: HostEntry?
    @Published private(set) var hostName: String = ""
    @Published private(set) var notice: String?
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var hasPicture = false
    @Published var textScale: Double = UserDefaults.standard.object(forKey: "textScale") as? Double ?? 2.0 {
        didSet {
            UserDefaults.standard.set(textScale, forKey: "textScale")
            applyDisplayMode()
        }
    }

    /// Ask the Mac for an HDR display (on iPhones whose screen can show it).
    @Published var hdrEnabled: Bool = UserDefaults.standard.object(forKey: "hdr") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hdrEnabled, forKey: "hdr")
            applyDisplayMode()
        }
    }

    /// Play the Mac's sound on the iPhone.
    @Published var soundEnabled: Bool = UserDefaults.standard.object(forKey: "sound") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(soundEnabled, forKey: "sound")
            updateSound()
        }
    }

    /// Mirror: the phone is the Mac's screen (macOS Screen Sharing). Extend: the phone is an extra
    /// display beside the Mac's own screens (Controlla Helper).
    enum DisplayMode: String, CaseIterable {
        case mirror, extend
    }

    /// The last mode the user picked; every connection starts in it.
    @Published var displayMode: DisplayMode = DisplayMode(rawValue: UserDefaults.standard.string(forKey: "displayMode") ?? "") ?? .mirror {
        didSet {
            guard displayMode != oldValue else { return }
            UserDefaults.standard.set(displayMode.rawValue, forKey: "displayMode")
            restartSession()
        }
    }

    /// Which side of the Mac's main display the phone goes on in Extend mode.
    @Published var extendSide: Arrangement = Arrangement(rawValue: UInt8(UserDefaults.standard.integer(forKey: "extendSide"))) ?? .right {
        didSet {
            UserDefaults.standard.set(Int(extendSide.rawValue), forKey: "extendSide")
            applyDisplayMode()
        }
    }

    /// The mode the current session is actually in (Extend falls back to Mirror without the helper).
    @Published private(set) var activeMode: DisplayMode = .mirror
    /// True while a live session reconnects into the other display mode.
    @Published private(set) var isSwitching = false

    /// Whether this iPhone's screen can show HDR at all.
    var hdrSupported: Bool { UIScreen.main.potentialEDRHeadroom > 1 }

    let renderer = FrameRenderer()
    let pointer = RemotePointer()
    private let sound = SoundRelay()

    private var client: RFBClient?
    private var helper: HelperClient?
    /// Shown once the fallback Mirror session is up.
    private var fallbackNotice: String?
    private var userClosed = false
    private var usedSavedCredentials = false
    private var pendingRemember: (user: String, pass: String)?
    private var viewSize: CGSize?
    private var resumeHost: HostEntry?
    /// The account the current session logged in with, kept in memory only, so a session ended by
    /// going to the background can be picked up again without asking.
    private var sessionCredentials: (user: String, pass: String)?
    private var resumeCredentials: (user: String, pass: String)?
    /// Where the current attempt is connecting: the host's own endpoint, or its internet address
    /// after the local network didn't answer.
    private var endpoint: NWEndpoint?
    private var triedRemote = false

    // Input state (main thread).
    private var buttons: UInt8 = 0
    private var shiftDown = Set<UInt16>()
    private var keysDown: [UInt16: UInt32] = [:]
    private var scrollRemainder = CGPoint.zero

    // MARK: Connect / disconnect

    func connect(to entry: HostEntry) {
        disconnect()
        host = entry
        hostName = entry.name
        notice = nil
        if let saved = CredentialStore.load(for: entry.id) {
            usedSavedCredentials = true
            pendingRemember = (saved.username, saved.password)
            start(username: saved.username, password: saved.password)
        } else {
            usedSavedCredentials = false
            phase = .login(error: nil)
        }
    }

    func login(username: String, password: String, remember: Bool) {
        guard let host else { return }
        pendingRemember = remember ? (username, password) : nil
        if !remember { CredentialStore.delete(for: host.id) }
        usedSavedCredentials = false
        start(username: username, password: password)
    }

    func disconnect() {
        closeSession()
        sessionCredentials = nil
        fallbackNotice = nil
        videoSize = .zero
        phase = .idle
    }

    private func closeSession() {
        userClosed = true
        client?.disconnect()
        client = nil
        helper?.disconnect()
        helper = nil
        sound.player = nil
        renderer.reset()
        hasPicture = false
    }

    /// Switches a live session to the newly picked display mode, with the same account.
    private func restartSession() {
        guard phase == .connected || phase == .authenticating, let creds = sessionCredentials else { return }
        closeSession()
        isSwitching = true
        notice = nil
        fallbackNotice = nil
        pendingRemember = nil
        start(username: creds.user, password: creds.pass)
    }

    /// iOS suspends a backgrounded app with its connection still open, which would leave the
    /// Mac on the virtual display indefinitely, so the session ends when the app leaves the screen.
    /// Ending it cleanly is also what gives the Mac its own screen back.
    func enterBackground() {
        guard phase == .connected || phase == .authenticating, let host, let creds = sessionCredentials else { return }
        resumeHost = host
        resumeCredentials = creds
        let task = UIApplication.shared.beginBackgroundTask(withName: "Disconnect")
        disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { UIApplication.shared.endBackgroundTask(task) }
    }

    /// Picks the session back up if it was ended by going to the background.
    func enterForeground() {
        let host = resumeHost, creds = resumeCredentials
        resumeHost = nil
        resumeCredentials = nil
        guard let host, let creds, phase == .idle else { return }
        self.host = host
        hostName = host.name
        notice = nil
        pendingRemember = nil
        usedSavedCredentials = CredentialStore.load(for: host.id) != nil
        start(username: creds.user, password: creds.pass)
    }

    /// Whether a session will be picked up again when the app returns.
    var isResuming: Bool { resumeHost != nil }

    var savedUsername: String? {
        host.flatMap { CredentialStore.load(for: $0.id)?.username }
    }

    private func start(username: String, password: String, mode: DisplayMode? = nil,
                       via endpoint: NWEndpoint? = nil) {
        guard let host else { return }
        client?.disconnect()
        client = nil
        helper?.disconnect()
        helper = nil
        userClosed = false
        self.endpoint = endpoint ?? host.endpoint
        triedRemote = endpoint != nil || host.isRemote
        sessionCredentials = (username, password)
        phase = .authenticating
        buttons = 0
        shiftDown = []
        keysDown = [:]

        let mode = mode ?? displayMode
        activeMode = mode
        if mode == .extend, let helperEndpoint = HelperClient.endpoint(for: self.endpoint ?? host.endpoint) {
            startHelper(endpoint: helperEndpoint, host: host, username: username, password: password)
            return
        }

        let client = RFBClient(endpoint: self.endpoint ?? host.endpoint)
        client.onConnected = { [weak self, weak client] info in
            guard let self, let client, self.client === client else { return }
            self.sessionStarted(info)
        }
        client.onFramebufferSize = { [weak self, weak client] size in
            guard let self, let client, self.client === client else { return }
            self.videoSize = size
        }
        client.onClose = { [weak self, weak client] error in
            guard let self, let client, self.client === client else { return }
            self.sessionEnded(error)
        }
        client.onPointer = { [weak self, weak client] change in
            guard let self, let client, self.client === client else { return }
            self.pointer.apply(change)
        }
        client.onSound = { [sound] unit in sound.play(unit) }
        pointer.begin(drawnHere: true)
        renderer.source = { [weak self, weak client] in
            guard let image = client?.takeFrameIfChanged() else { return nil }
            if self?.hasPicture == false { self?.hasPicture = true }
            return image
        }
        self.client = client
        applyDisplayMode()
        client.connect(username: username, password: password)
    }

    private func sessionStarted(_ info: RFBClient.SessionInfo) {
        if let host, let creds = pendingRemember {
            CredentialStore.save(username: creds.user, password: creds.pass, for: host.id)
        }
        pendingRemember = nil
        if !info.name.isEmpty { hostName = info.name }
        if info.observeOnly {
            notice = "This account can only watch the Mac's screen, not control it."
        } else if !info.highPerformance {
            notice = "This Mac can't create a virtual display, so you're seeing its own screen."
        }
        if let fallbackNotice {
            notice = fallbackNotice
            self.fallbackNotice = nil
        }
        phase = .connected
        renderer.start()
        updateSound()
    }

    // MARK: Extend (Controlla Helper)

    private func startHelper(endpoint: NWEndpoint, host: HostEntry, username: String, password: String) {
        let helper = HelperClient(endpoint: endpoint, hostID: host.id)
        helper.onConnected = { [weak self, weak helper] name in
            guard let self, let helper, self.helper === helper else { return }
            if let creds = self.pendingRemember {
                CredentialStore.save(username: creds.user, password: creds.pass, for: host.id)
            }
            self.pendingRemember = nil
            if !name.isEmpty { self.hostName = name }
            self.phase = .connected
            self.renderer.start()
            self.updateSound()
        }
        helper.onFramebufferSize = { [weak self, weak helper] size in
            guard let self, let helper, self.helper === helper else { return }
            self.videoSize = size
        }
        helper.onNotice = { [weak self, weak helper] text in
            guard let self, let helper, self.helper === helper else { return }
            self.notice = text
        }
        helper.onClose = { [weak self, weak helper] error in
            guard let self, let helper, self.helper === helper else { return }
            self.helperEnded(error, username: username, password: password)
        }
        renderer.source = { [weak self, weak helper] in
            guard let picture = helper?.takeFrameIfChanged() else { return nil }
            if self?.hasPicture == false { self?.hasPicture = true }
            return picture
        }
        pointer.begin(drawnHere: false)
        self.helper = helper
        applyDisplayMode()
        helper.connect(username: username, password: password)
    }

    private func helperEnded(_ error: Error?, username: String, password: String) {
        helper = nil
        sound.player = nil
        renderer.reset()
        hasPicture = false
        guard !userClosed else { return }
        switch error as? HelperClient.HelperError {
        case .unreachable? where phase == .authenticating && !triedRemote && host?.remoteEndpoint != nil:
            // Not on the local network (probably away from home): try the Mac's internet address.
            start(username: username, password: password, mode: .extend, via: host?.remoteEndpoint)
        case .unreachable? where phase == .authenticating:
            // No helper on this Mac: mirror instead, and keep Extend as the saved choice.
            fallbackNotice = "Controlla Helper isn't running on this Mac, so you're mirroring."
            start(username: username, password: password, mode: .mirror, via: triedRemote ? endpoint : nil)
        case let .authFailed(reason)?:
            if usedSavedCredentials, let host { CredentialStore.delete(for: host.id) }
            usedSavedCredentials = false
            pendingRemember = nil
            sessionCredentials = nil
            phase = .login(error: reason)
        default:
            sessionCredentials = nil
            phase = .failed(error?.localizedDescription ?? "The connection was closed.")
        }
    }

    private func updateSound() {
        // The Mac's sound only comes through Screen Sharing, so there is none in Extend mode.
        if soundEnabled, phase == .connected, client != nil {
            if sound.player == nil { sound.player = AudioPlayer() }
        } else {
            sound.player = nil
        }
    }

    private func sessionEnded(_ error: Error?) {
        let wasConnecting = phase == .authenticating
        let creds = sessionCredentials
        client = nil
        sessionCredentials = nil
        sound.player = nil
        renderer.reset()
        hasPicture = false
        guard !userClosed else { return }
        // The Mac didn't answer on the local network (the iPhone is probably away from home):
        // try its internet address before giving up.
        if wasConnecting, error is NWError, !triedRemote, let creds, let remote = host?.remoteEndpoint {
            start(username: creds.user, password: creds.pass, via: remote)
            return
        }
        if case RFBClient.RFBError.authFailed(let reason)? = error {
            if usedSavedCredentials, let host { CredentialStore.delete(for: host.id) }
            usedSavedCredentials = false
            pendingRemember = nil
            phase = .login(error: reason)
        } else if wasConnecting, error is NWError, triedRemote {
            phase = .failed("Couldn't reach \(hostName) over the internet. Check that Tailscale (or your VPN) is on, on both the iPhone and the Mac, and that the Mac is awake.")
        } else {
            phase = .failed(error?.localizedDescription ?? "The connection was closed.")
        }
    }

    /// Whether the current session goes over the internet rather than the local network.
    var isRemoteSession: Bool {
        guard let endpoint else { return false }
        if case .service = endpoint { return false }
        return host?.remoteAddress != nil
    }

    // MARK: Display size

    /// Called by the remote view whenever its size (orientation) changes, in points.
    func viewSizeChanged(_ size: CGSize) {
        viewSize = size
        applyDisplayMode()
    }

    private func applyDisplayMode() {
        guard client != nil || helper != nil else { return }
        // Before the remote view has laid out, assume it will fill the screen.
        let size = viewSize ?? UIScreen.main.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        var w = size.width * textScale, h = size.height * textScale
        // The Mac's virtual displays top out at 3840×2160 pixels.
        let fit = min(1, 3840 / w, 2160 / h)
        w = (w * fit).rounded(.down); h = (h * fit).rounded(.down)
        let pw = max(Int(w) & ~1, 320), ph = max(Int(h) & ~1, 240)
        if let helper {
            helper.setDisplay(widthPx: pw, heightPx: ph, arrangement: extendSide)
            return
        }
        let hdr = hdrEnabled && hdrSupported && !RFBClient.hevcUnavailable
        client?.setDisplayMode(.init(pixelWidth: pw, pixelHeight: ph, pointWidth: pw, pointHeight: ph, hdr: hdr))
    }

    // MARK: Input

    /// A key combination for the Shortcuts menu: HID usages for the modifiers and the key.
    struct Shortcut: Identifiable {
        let name: String
        let symbol: String
        let modifiers: [UInt16]
        let key: UInt16
        var id: String { name }
    }

    static let cmd: UInt16 = 0xE3, shift: UInt16 = 0xE1, opt: UInt16 = 0xE2, ctrl: UInt16 = 0xE0

    static let shortcutGroups: [(title: String, items: [Shortcut])] = [
        ("Editing", [
            Shortcut(name: "Copy", symbol: "doc.on.doc", modifiers: [cmd], key: 0x06),
            Shortcut(name: "Cut", symbol: "scissors", modifiers: [cmd], key: 0x1B),
            Shortcut(name: "Paste", symbol: "doc.on.clipboard", modifiers: [cmd], key: 0x19),
            Shortcut(name: "Undo", symbol: "arrow.uturn.backward", modifiers: [cmd], key: 0x1D),
            Shortcut(name: "Redo", symbol: "arrow.uturn.forward", modifiers: [cmd, shift], key: 0x1D),
            Shortcut(name: "Select All", symbol: "checkmark.rectangle", modifiers: [cmd], key: 0x04),
            Shortcut(name: "Find", symbol: "magnifyingglass", modifiers: [cmd], key: 0x09),
            Shortcut(name: "Save", symbol: "square.and.arrow.down", modifiers: [cmd], key: 0x16),
        ]),
        ("Apps & Windows", [
            Shortcut(name: "Spotlight", symbol: "magnifyingglass.circle", modifiers: [cmd], key: 0x2C),
            Shortcut(name: "Switch App", symbol: "square.stack", modifiers: [cmd], key: 0x2B),
            Shortcut(name: "Mission Control", symbol: "rectangle.3.group", modifiers: [ctrl], key: 0x52),
            Shortcut(name: "App Windows", symbol: "macwindow.on.rectangle", modifiers: [ctrl], key: 0x51),
            Shortcut(name: "New Tab", symbol: "plus.square.on.square", modifiers: [cmd], key: 0x17),
            Shortcut(name: "Close Window", symbol: "xmark.square", modifiers: [cmd], key: 0x1A),
            Shortcut(name: "Quit App", symbol: "power", modifiers: [cmd], key: 0x14),
        ]),
        ("System", [
            Shortcut(name: "Screenshot Area", symbol: "camera.viewfinder", modifiers: [cmd, shift], key: 0x21),
            Shortcut(name: "Screenshot Tools", symbol: "camera", modifiers: [cmd, shift], key: 0x22),
            Shortcut(name: "Force Quit…", symbol: "exclamationmark.octagon", modifiers: [cmd, opt], key: 0x29),
            Shortcut(name: "Lock Screen", symbol: "lock", modifiers: [ctrl, cmd], key: 0x14),
        ]),
    ]

    /// Presses a key combination on the Mac: modifiers down, key down and up, modifiers up.
    func sendShortcut(_ s: Shortcut) {
        for m in s.modifiers { send(.key(hidUsage: m, down: true)) }
        send(.key(hidUsage: s.key, down: true))
        send(.key(hidUsage: s.key, down: false))
        for m in s.modifiers.reversed() { send(.key(hidUsage: m, down: false)) }
    }

    func send(_ message: Message) {
        if let helper {
            // The helper takes the view's normalized messages as they are.
            helper.send(message)
            return
        }
        guard let client else { return }
        switch message {
        case let .pointer(kind, x, y, button):
            let size = client.framebufferSize
            guard size.width > 0 else { return }
            let px = Int((CGFloat(x) * (size.width - 1)).rounded())
            let py = Int((CGFloat(y) * (size.height - 1)).rounded())
            let bit: UInt8 = button == .left ? 1 : (button == .middle ? 2 : 4)
            switch kind {
            case .down: buttons |= bit
            case .up: buttons &= ~bit
            case .move: break
            }
            client.pointer(x: px, y: py, buttons: buttons)

        case let .scroll(dx, dy):
            scrollRemainder.x += CGFloat(dx)
            scrollRemainder.y += CGFloat(dy)
            let ix = Int(scrollRemainder.x), iy = Int(scrollRemainder.y)
            guard ix != 0 || iy != 0 else { return }
            scrollRemainder.x -= CGFloat(ix)
            scrollRemainder.y -= CGFloat(iy)
            client.scroll(dx: ix, dy: iy)

        case let .key(usage, down):
            if Keysyms.isShift(usage) {
                if down { shiftDown.insert(usage) } else { shiftDown.remove(usage) }
            }
            if down {
                guard let sym = Keysyms.forUsage(usage, shift: !shiftDown.isEmpty) else { return }
                keysDown[usage] = sym
                client.key(sym, down: true)
            } else if let sym = keysDown.removeValue(forKey: usage) {
                client.key(sym, down: false)
            }

        case let .text(text):
            for c in text {
                guard let sym = Keysyms.forCharacter(c) else { continue }
                client.key(sym, down: true)
                client.key(sym, down: false)
            }

        default:
            break
        }
    }
}

/// Hands the Mac's sound from the media thread to whichever player is current (none when sound
/// is off).
final class SoundRelay {
    private let lock = NSLock()
    private var current: AudioPlayer?

    var player: AudioPlayer? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set {
            lock.lock()
            let old = current
            current = newValue
            lock.unlock()
            if old !== newValue { old?.stop() }
        }
    }

    func play(_ unit: Data) { player?.enqueue(unit) }
}

/// Mac account credentials, stored only in the iPhone's Keychain (this device only).
enum CredentialStore {
    private static let service = "com.kish.controlla.credentials"

    struct Credentials: Codable {
        let username: String
        let password: String
    }

    static func save(username: String, password: String, for hostID: String) {
        guard let data = try? JSONEncoder().encode(Credentials(username: username, password: password)) else { return }
        delete(for: hostID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(for hostID: String) -> Credentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    static func delete(for hostID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
