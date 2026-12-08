import Foundation
import Network

struct HostEntry: Identifiable, Hashable {
    let id: String          // stable key used for pinning / saved credentials
    let name: String
    /// Where to connect first: the Bonjour service when the Mac is on this network, otherwise
    /// its internet address.
    let endpoint: NWEndpoint
    let isManual: Bool
    /// The Mac's internet address (for example its Tailscale name), as typed, if one is set.
    var remoteAddress: String? = nil

    /// The internet address as an endpoint, to fall back on when `endpoint` can't be reached.
    var remoteEndpoint: NWEndpoint? { remoteAddress.flatMap(HostBrowser.endpoint(for:)) }

    /// Whether this entry is reached over the internet rather than the local network.
    var isRemote: Bool {
        if case .service = endpoint { return false }
        return remoteAddress != nil
    }

    static func == (a: HostEntry, b: HostEntry) -> Bool {
        a.id == b.id && a.endpoint == b.endpoint && a.remoteAddress == b.remoteAddress
    }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Finds Macs with Screen Sharing turned on (Bonjour `_rfb._tcp`), plus hosts added by address.
/// A Mac found by Bonjour can be given an internet address (such as its Tailscale name), so it
/// stays in the list and can be reached when the iPhone is away from home.
final class HostBrowser: ObservableObject {
    static let serviceType = "_rfb._tcp"
    static let defaultPort: UInt16 = 5900

    /// Macs Bonjour sees right now.
    @Published private(set) var discovered: [HostEntry] = []
    /// Macs with an internet address that Bonjour doesn't see right now.
    @Published private(set) var away: [HostEntry] = []
    @Published private(set) var manual: [HostEntry] = []
    @Published private(set) var browsing = false
    @Published private(set) var error: String?

    private var browser: NWBrowser?
    private var failures = 0
    private var bonjourNames: [String: NWEndpoint] = [:]
    private let manualKey = "manualHosts"
    private let remoteKey = "remoteAddresses"

    init() {
        loadManual()
        rebuild()
    }

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        b.stateUpdateHandler = { [weak self, weak b] state in
            DispatchQueue.main.async {
                guard let self, let b, self.browser === b else { return }
                switch state {
                case .ready:
                    self.browsing = true
                    self.error = nil
                    self.failures = 0
                case let .failed(e):
                    // Usually the link to the system's Bonjour service went stale while the app
                    // was in the background (DefunctConnection). Start over quietly; only say
                    // something if it keeps failing.
                    self.failures += 1
                    if self.failures >= 3 { self.error = e.localizedDescription }
                    self.restart(after: min(Double(self.failures), 5))
                case let .waiting(e):
                    if case .dns(-65569) = e {  // kDNSServiceErr_DefunctConnection
                        self.restart(after: 0.5)
                    } else {
                        // For example Local Network access turned off for Controlla.
                        self.error = e.localizedDescription
                    }
                default: break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var names: [String: NWEndpoint] = [:]
            for r in results {
                if case let .service(name, _, _, _) = r.endpoint { names[name] = r.endpoint }
            }
            DispatchQueue.main.async {
                self?.bonjourNames = names
                self?.rebuild()
            }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        browsing = false
    }

    /// A fresh browser, for when the app returns to the screen (iOS may have let the old one go
    /// stale while the app was suspended).
    func restart(after delay: TimeInterval = 0) {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.start() }
    }

    // MARK: Internet addresses

    /// Sets (or, with an empty string, clears) the internet address of a Mac found by Bonjour.
    func setRemoteAddress(_ address: String, for entry: HostEntry) {
        guard let name = Self.bonjourName(of: entry) else { return }
        var saved = remoteAddresses
        if let parsed = Self.parse(address) {
            saved[name] = Self.key(parsed.host, parsed.port)
        } else {
            saved.removeValue(forKey: name)
        }
        UserDefaults.standard.set(saved, forKey: remoteKey)
        rebuild()
    }

    private var remoteAddresses: [String: String] {
        UserDefaults.standard.dictionary(forKey: remoteKey) as? [String: String] ?? [:]
    }

    private static func bonjourName(of entry: HostEntry) -> String? {
        entry.id.hasPrefix("bonjour:") ? String(entry.id.dropFirst("bonjour:".count)) : nil
    }

    private func rebuild() {
        let remote = remoteAddresses
        discovered = bonjourNames.map { name, endpoint in
            HostEntry(id: "bonjour:\(name)", name: name, endpoint: endpoint, isManual: false, remoteAddress: remote[name])
        }.sorted { $0.name < $1.name }
        away = remote.compactMap { name, address in
            guard bonjourNames[name] == nil, let endpoint = Self.endpoint(for: address) else { return nil }
            return HostEntry(id: "bonjour:\(name)", name: name, endpoint: endpoint, isManual: false, remoteAddress: address)
        }.sorted { $0.name < $1.name }
    }

    // MARK: Manual hosts

    func addManual(address: String) {
        guard let parsed = Self.parse(address) else { return }
        let key = Self.key(parsed.host, parsed.port)
        var saved = UserDefaults.standard.stringArray(forKey: manualKey) ?? []
        if !saved.contains(key) { saved.append(key) }
        UserDefaults.standard.set(saved, forKey: manualKey)
        loadManual()
    }

    func removeManual(_ entry: HostEntry) {
        var saved = UserDefaults.standard.stringArray(forKey: manualKey) ?? []
        saved.removeAll { "manual:\($0)" == entry.id }
        UserDefaults.standard.set(saved, forKey: manualKey)
        loadManual()
    }

    private func loadManual() {
        let saved = UserDefaults.standard.stringArray(forKey: manualKey) ?? []
        manual = saved.compactMap { key in
            guard let endpoint = Self.endpoint(for: key) else { return nil }
            return HostEntry(id: "manual:\(key)", name: key, endpoint: endpoint, isManual: true)
        }
    }

    // MARK: Addresses

    /// Splits "host", "host:port", "[ipv6]:port" or a bare IPv6 address.
    static func parse(_ address: String) -> (host: String, port: UInt16)? {
        var host = address.trimmingCharacters(in: .whitespaces)
        var port = defaultPort
        // A bare IPv6 address has several colons and no port.
        let isBracketed = host.hasPrefix("[")
        if let colon = host.lastIndex(of: ":"), isBracketed ? host[..<colon].hasSuffix("]") : host.filter({ $0 == ":" }).count == 1,
           let p = UInt16(host[host.index(after: colon)...]) {
            port = p
            host = String(host[..<colon])
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host.isEmpty ? nil : (host, port)
    }

    /// The stored form, "host:port" (the port is always after the last colon).
    private static func key(_ host: String, _ port: UInt16) -> String { "\(host):\(port)" }

    /// The endpoint for a stored "host:port" key.
    static func endpoint(for key: String) -> NWEndpoint? {
        guard let colon = key.lastIndex(of: ":"), colon != key.startIndex,
              let port = NWEndpoint.Port(String(key[key.index(after: colon)...])) else { return nil }
        return .hostPort(host: NWEndpoint.Host(String(key[..<colon])), port: port)
    }

    /// Whether `address` is a literal IP address that's reachable from the whole internet, which
    /// would mean Screen Sharing is exposed publicly. Private, Tailscale (100.64/10 and
    /// fd7a:115c:a1e0::/48, inside fc00::/7), link-local and loopback addresses, and names, are fine.
    static func isPublicIP(_ address: String) -> Bool {
        guard let host = parse(address)?.host else { return false }
        if let v4 = IPv4Address(host) {
            let b = Array(v4.rawValue)
            switch (b[0], b[1]) {
            case (10, _), (127, _), (0, _): return false
            case (172, 16...31), (192, 168), (169, 254): return false
            case (100, 64...127): return false
            default: return b[0] < 224
            }
        }
        if let v6 = IPv6Address(host) {
            let b = Array(v6.rawValue)
            if v6 == .loopback || v6.isLinkLocal { return false }
            if b[0] & 0xFE == 0xFC { return false }  // unique local, includes Tailscale
            if let mapped = v6.asIPv4 { return isPublicIP("\(mapped)") }
            return b[0] & 0xE0 == 0x20               // global unicast 2000::/3
        }
        return false
    }
}
