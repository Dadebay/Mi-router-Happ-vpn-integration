import Libbox
import Network

/// What sing-box (libbox) asks of iOS. Used by the tunnel extension and, without a tunnel, by the app's pings.
final class EnginePlatform: NSObject, @unchecked Sendable {
    private let openTunnel: ((LibboxTunOptionsProtocol) throws -> Int32)?
    private var monitor: NWPathMonitor?

    init(openTunnel: ((LibboxTunOptionsProtocol) throws -> Int32)? = nil) { self.openTunnel = openTunnel }

    func makeServer(basePath: String) throws -> LibboxCommandServer {
        let setup = LibboxSetupOptions()
        setup.basePath = basePath
        setup.workingPath = basePath + "/sing-box"
        setup.tempPath = NSTemporaryDirectory()
        setup.logMaxLines = 50
        var error: NSError?
        LibboxSetup(setup, &error)
        if let error { throw error }
        guard let server = LibboxNewCommandServer(self, self, &error) else { throw error ?? VpnError.tunnel }
        return server
    }
}

extension EnginePlatform: LibboxPlatformInterfaceProtocol {
    func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let options, let ret0_, let openTunnel else { throw VpnError.tunnel }
        ret0_.pointee = try openTunnel(options)
    }

    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let first = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let target = listener
        monitor.pathUpdateHandler = { path in
            if let interface = Self.physical(path).first {
                FragmentRelay.interface = UInt32(interface.index)
                target.updateDefaultInterface(interface.name, interfaceIndex: Int32(interface.index),
                                              isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            } else {
                target.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            }
            first.signal()
        }
        monitor.start(queue: DispatchQueue(label: "path"))
        first.wait() // sing-box dials right after this and needs to know the interface
    }

    func closeDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        monitor?.cancel()
        monitor = nil
    }

    func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        guard let path = monitor?.currentPath else { return Interfaces([]) }
        // sing-box reads addresses and flags itself on Apple systems.
        return Interfaces(Self.physical(path).map {
            let item = LibboxNetworkInterface()
            item.name = $0.name
            item.index = Int32($0.index)
            switch $0.type {
            case .wifi: item.type = LibboxInterfaceTypeWIFI
            case .cellular: item.type = LibboxInterfaceTypeCellular
            case .wiredEthernet: item.type = LibboxInterfaceTypeEthernet
            default: item.type = LibboxInterfaceTypeOther
            }
            return item
        })
    }

    /// Without VPN interfaces, so that the app's pings measure the server itself while connected.
    private static func physical(_ path: NWPath) -> [NWInterface] {
        path.status == .unsatisfied ? [] : path.availableInterfaces.filter { $0.type != .other }
    }

    private final class Interfaces: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var items: ArraySlice<LibboxNetworkInterface>
        init(_ items: [LibboxNetworkInterface]) { self.items = items[...] }
        func hasNext() -> Bool { !items.isEmpty }
        func next() -> LibboxNetworkInterface? { items.popFirst() }
    }

    func underNetworkExtension() -> Bool { true }
    func includeAllNetworks() -> Bool { false }
    func usePlatformAutoDetectControl() -> Bool { false }
    func usePlatformAutoDetectInterfaceControl() -> Bool { false }
    func autoDetectControl(_ fd: Int32) throws {}
    func autoDetectInterfaceControl(_ fd: Int32) throws {}
    func useProcFS() -> Bool { false }
    func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32,
                             destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner {
        throw VpnError.tunnel // iOS does not tell which app owns a connection
    }
    func localDNSTransport() -> LibboxLocalDNSTransportProtocol? { nil }
    func readWIFIState() -> LibboxWIFIState? { nil }
    func systemCertificates() -> LibboxStringIteratorProtocol? { nil }
    func clearDNSCache() {}
    func send(_ notification: LibboxNotification?) throws {}
}

extension EnginePlatform: LibboxCommandServerHandlerProtocol {
    func serviceStop() throws {}
    func serviceReload() throws {}
    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus { LibboxSystemProxyStatus() }
    func setSystemProxyEnabled(_ enabled: Bool) throws {}
    func writeDebugMessage(_ message: String?) {}
}
