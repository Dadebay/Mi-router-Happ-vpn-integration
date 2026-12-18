import CryptoKit
import NetworkExtension
import UIKit
import UserNotifications

@MainActor
final class VpnModel: ObservableObject {
    @Published private(set) var profiles: [Outbound] = []
    @Published private(set) var selected = ""
    @Published private(set) var status = NEVPNStatus.disconnected
    @Published private(set) var busy = false
    /// Server tag -> delay in ms, -1 = no answer.
    @Published private(set) var delays: [String: Int] = [:]
    @Published private(set) var pinging = false
    /// Speed and data used while connected.
    @Published private(set) var stats = ""
    private var statsTask: Task<Void, Never>?
    @Published var message = ""
    private var manager: NETunnelProviderManager?

    init() {
        (profiles, selected) = Store.load()
        if profiles.isEmpty, let bundled = Self.resource("router_servers", "txt") {
            save(Profiles.fromRouter(String(decoding: bundled, as: UTF8.self)), selected: "")
        }
        NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.statusChanged() }
        }
        Task {
            manager = try? await NETunnelProviderManager.loadAllFromPreferences().first
            statusChanged()
        }
        ping()
    }

    func ping() {
        guard !pinging, !profiles.isEmpty else { return }
        pinging = true
        delays = [:]
        let measured = profiles
        Task {
            do { try await Pinger.run(measured) { self.delays[$0] = $1 } } catch { message = error.localizedDescription }
            pinging = false
        }
    }

    /// Servers that did not answer go last; not while measuring, so rows do not jump under a finger.
    var sorted: [Outbound] {
        pinging ? profiles : profiles.filter { delays[$0.tag] != -1 } + profiles.filter { delays[$0.tag] == -1 }
    }

    /// Servers baked in at build time; the file is absent when nothing is bundled.
    private static func resource(_ name: String, _ type: String) -> Data? {
        Bundle.main.url(forResource: name, withExtension: type).flatMap { try? Data(contentsOf: $0) }
    }

    private func statusChanged() {
        let previous = status
        status = manager?.connection.status ?? .disconnected
        if status == .connected {
            if statsTask == nil { statsTask = Task { await watchTraffic() } }
        } else {
            statsTask?.cancel()
            statsTask = nil
            stats = ""
        }
        guard status == .disconnected, previous != .disconnected, let connection = manager?.connection else { return }
        connection.fetchLastDisconnectError { error in
            guard let text = error?.localizedDescription else { return }
            Task { @MainActor in self.message = text }
        }
    }

    private func watchTraffic() async {
        var last: (traffic: Traffic, at: Date)?
        while !Task.isCancelled {
            if let now = await traffic(), !Task.isCancelled {
                let at = Date()
                stats = now.text(since: last?.traffic, seconds: last.map { at.timeIntervalSince($0.at) } ?? 0)
                last = (now, at)
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func traffic() async -> Traffic? {
        guard let session = manager?.connection as? NETunnelProviderSession else { return nil }
        let reply: Data? = await withCheckedContinuation { done in
            do { try session.sendProviderMessage(Data()) { done.resume(returning: $0) } }
            catch { done.resume(returning: nil) }
        }
        return reply.flatMap { try? JSONDecoder().decode(Traffic.self, from: $0) }
    }

    func toggle() {
        message = ""
        switch status {
        case .connected, .connecting, .reasserting: manager?.connection.stopVPNTunnel()
        case .disconnecting: break
        default: run { try await self.connect() }
        }
    }

    private func connect() async throws {
        guard !profiles.isEmpty else { throw VpnError.noServers }
        let manager = self.manager ?? NETunnelProviderManager()
        let settings = NETunnelProviderProtocol()
        settings.providerBundleIdentifier = Bundle.main.bundleIdentifier! + ".tunnel"
        settings.serverAddress = "Mine VPN"
        manager.protocolConfiguration = settings
        manager.localizedDescription = "Mine VPN"
        manager.isEnabled = true
        do { try await manager.saveToPreferences() } catch { throw VpnError.vpnPermission }
        try await manager.loadFromPreferences() // a just-saved configuration cannot start before this
        self.manager = manager
        // The tunnel shows its traffic in a notification; refusing only hides that.
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        try manager.connection.startVPNTunnel()
    }

    func choose(_ tag: String) {
        guard tag != selected else { return }
        save(profiles, selected: tag)
        if status == .connected, let session = manager?.connection as? NETunnelProviderSession {
            try? session.sendProviderMessage(Data([1])) // reload with the new choice
        }
    }

    func add(_ input: String, done: @escaping () -> Void) {
        run {
            let keys = Self.resource("crypt5-keys", "json")
                .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
            let added = try await Profiles.parseInput(input, crypt5Keys: keys, fetch: Self.fetch)
            var next = self.profiles
            for outbound in added { Profiles.add(outbound, to: &next) }
            self.save(next, selected: self.selected)
            self.message = String(format: NSLocalizedString("added", comment: ""), added.count)
            self.ping()
            done()
        }
    }

    func clear() { save([], selected: "") }

    private func save(_ next: [Outbound], selected tag: String) {
        do {
            try Store.save(next, selected: tag)
            (profiles, selected) = (next, tag)
        } catch { message = error.localizedDescription }
    }

    private func run(_ task: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            do { try await task() } catch { message = error.localizedDescription }
            busy = false
        }
    }

    /// Happ-style providers bind a subscription to this id; same value is shown in the app.
    static let hwid: String = {
        let id = UIDevice.current.identifierForVendor?.uuidString ?? ""
        return SHA256.hash(data: Data("happrouter:\(id)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    private static func fetch(_ address: String) async throws -> String {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https" else { throw VpnError.subscription }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Happ/4.8.0", forHTTPHeaderField: "User-Agent")
        request.setValue(hwid, forHTTPHeaderField: "x-hwid")
        request.setValue("iOS", forHTTPHeaderField: "x-device-os")
        request.setValue(UIDevice.current.systemVersion, forHTTPHeaderField: "x-ver-os")
        request.setValue(UIDevice.current.model, forHTTPHeaderField: "x-device-model")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              data.count <= 512 * 1024 else { throw VpnError.subscription }
        return String(decoding: data, as: UTF8.self)
    }
}
