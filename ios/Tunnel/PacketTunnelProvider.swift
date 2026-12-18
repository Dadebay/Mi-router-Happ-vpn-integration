import Libbox
import NetworkExtension

/// sing-box (libbox) behind iOS's packet tunnel. The app writes Store; this process only reads it.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private static let relay = FragmentRelay()
    /// Serial: start, reload and stop never overlap. libbox blocks while it calls back into this class.
    private let work = DispatchQueue(label: "tunnel")
    private var server: LibboxCommandServer?
    private var notice: TrafficNotice?
    private lazy var platform = EnginePlatform { [weak self] options in
        guard let self else { throw VpnError.tunnel }
        return try openTunnel(options)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        nonisolated(unsafe) let completionHandler = completionHandler
        work.async { [self] in
            do {
                try? FileManager.default.removeItem(at: Store.log) // fresh log per connection
                LibboxSetMemoryLimit(true)
                server = try platform.makeServer(basePath: Store.container.path)
                try startService()
                notice = TrafficNotice()
                completionHandler(nil)
            } catch {
                stopService()
                completionHandler(error)
            }
        }
    }

    private func startService() throws {
        let (profiles, selected) = Store.load()
        let config = try Profiles.config(Self.relay.route(profiles), selected: selected, logPath: Store.log.path)
        try server?.startOrReloadService(config, options: LibboxOverrideOptions())
    }

    private func stopService() {
        notice?.stop()
        notice = nil
        try? server?.closeService()
        server?.close()
        server = nil
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let completionHandler = completionHandler
        work.async { [self] in
            stopService()
            completionHandler()
        }
    }

    /// Empty message: how much traffic so far? Anything else: the chosen server changed.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        if messageData.isEmpty {
            completionHandler?(TrafficNotice.read().flatMap { try? JSONEncoder().encode($0) })
            return
        }
        nonisolated(unsafe) let completionHandler = completionHandler
        work.async { [self] in
            do { try startService() } catch { cancelTunnelWithError(error) }
            completionHandler?(nil)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        server?.pause()
        completionHandler()
    }

    override func wake() { server?.wake() }

    private func openTunnel(_ options: LibboxTunOptionsProtocol) throws -> Int32 {
        let applied = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failure: Error?
        setTunnelNetworkSettings(try networkSettings(options)) { failure = $0; applied.signal() }
        applied.wait()
        if let failure { throw failure }
        let descriptor = LibboxGetTunnelFileDescriptor()
        guard descriptor >= 0 else { throw VpnError.tunnel }
        return descriptor
    }

    private func networkSettings(_ options: LibboxTunOptionsProtocol) throws -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: options.getMTU())
        let dns = NEDNSSettings(servers: [try options.getDNSServerAddress().value])
        dns.matchDomains = [""] // every lookup, also while iOS prefers another resolver
        settings.dnsSettings = dns

        let v4 = Self.prefixes(options.getInet4Address())
        let ipv4 = NEIPv4Settings(addresses: v4.map { $0.address() }, subnetMasks: v4.map { $0.mask() })
        ipv4.includedRoutes = [.default()]
        settings.ipv4Settings = ipv4

        let v6 = Self.prefixes(options.getInet6Address())
        let ipv6 = NEIPv6Settings(addresses: v6.map { $0.address() },
                                  networkPrefixLengths: v6.map { NSNumber(value: $0.prefix()) })
        ipv6.includedRoutes = [.default()]
        settings.ipv6Settings = ipv6
        return settings
    }

    private static func prefixes(_ iterator: LibboxRoutePrefixIteratorProtocol?) -> [LibboxRoutePrefix] {
        var list: [LibboxRoutePrefix] = []
        while let iterator, iterator.hasNext(), let prefix = iterator.next() { list.append(prefix) }
        return list
    }
}
