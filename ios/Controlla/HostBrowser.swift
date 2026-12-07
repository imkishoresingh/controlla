import Foundation
import Network

struct HostEntry: Identifiable, Hashable {
    let id: String          // stable key used for pinning / saved credentials
    let name: String
    let endpoint: NWEndpoint
    let isManual: Bool

    static func == (a: HostEntry, b: HostEntry) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Finds Macs with Screen Sharing turned on (Bonjour `_rfb._tcp`), plus hosts added by address.
final class HostBrowser: ObservableObject {
    static let serviceType = "_rfb._tcp"
    static let defaultPort: UInt16 = 5900

    @Published private(set) var discovered: [HostEntry] = []
    @Published private(set) var manual: [HostEntry] = []
    @Published private(set) var browsing = false
    @Published private(set) var error: String?

    private var browser: NWBrowser?
    private let manualKey = "manualHosts"

    init() {
        loadManual()
    }

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        b.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready: self?.browsing = true; self?.error = nil
                case let .failed(e), let .waiting(e): self?.error = e.localizedDescription
                default: break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let entries: [HostEntry] = results.compactMap { r in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                return HostEntry(id: "bonjour:\(name)", name: name, endpoint: r.endpoint, isManual: false)
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self?.discovered = entries }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        browsing = false
    }

    func addManual(address: String) {
        var host = address.trimmingCharacters(in: .whitespaces)
        var port = Self.defaultPort
        // "host:port" or "[ipv6]:port"; a bare IPv6 address has several colons and no port.
        let isBracketed = host.hasPrefix("[")
        if let colon = host.lastIndex(of: ":"), isBracketed ? host[..<colon].hasSuffix("]") : host.filter({ $0 == ":" }).count == 1,
           let p = UInt16(host[host.index(after: colon)...]) {
            port = p
            host = String(host[..<colon])
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return }
        let key = "\(host):\(port)"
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
            guard let colon = key.lastIndex(of: ":"), let port = NWEndpoint.Port(String(key[key.index(after: colon)...])) else { return nil }
            let host = String(key[..<colon])
            return HostEntry(id: "manual:\(key)", name: key, endpoint: .hostPort(host: NWEndpoint.Host(host), port: port), isManual: true)
        }
    }
}
