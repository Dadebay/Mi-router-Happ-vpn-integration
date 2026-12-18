import Foundation

/// Happ's fragment=3,1,tlshello, done as Xray does it: every 3 bytes of the TLS ClientHello become
/// their own TLS record, sent 1 ms apart. sing-box's own tls.fragment does not get past the same DPI,
/// so servers marked with "fragment" are dialed through this loopback relay (see android FragmentRelay.java).
final class FragmentRelay: @unchecked Sendable {
    static let piece = 3
    /// Outgoing connections leave through this interface, never through the VPN; 0 = let iOS choose.
    nonisolated(unsafe) static var interface: UInt32 = 0
    private struct Target { var hosts: [String]; let port: Int }
    private let lock = NSLock()
    /// Host and identity -> local relay port; one listener per real server for the process's lifetime.
    private var ports: [String: Int] = [:]
    private var targets: [String: Target] = [:]

    /// Copy of profiles where fragment servers point at 127.0.0.1:relay; tags stay the same.
    func route(_ profiles: [Outbound]) throws -> [Outbound] {
        let identities = try profiles.map(Self.identity)
        return try zip(profiles, identities).map { outbound, identity in
            guard var tls = outbound["tls"] as? [String: Any], tls["fragment"] as? Bool == true,
                  let server = outbound["server"] as? String, let port = outbound["server_port"] as? Int
            else { return outbound }
            tls["fragment"] = nil
            // Every address of that same server (equal but for tag and IP), its own first.
            var hosts = [server]
            for (other, id) in zip(profiles, identities) where id == identity {
                if let host = other["server"] as? String, !hosts.contains(host) { hosts.append(host) }
            }
            var copy = outbound
            copy["tls"] = tls
            copy["server"] = "127.0.0.1"
            copy["server_port"] = try listen(key: server + " " + identity, target: Target(hosts: hosts, port: port))
            return copy
        }
    }

    /// Everything that decides which server answers, i.e. all settings except the name and the IP.
    private static func identity(_ outbound: Outbound) throws -> String {
        let rest = outbound.filter { $0.key != "tag" && $0.key != "server" }
        return String(decoding: try JSONSerialization.data(withJSONObject: rest, options: .sortedKeys), as: UTF8.self)
    }

    private func listen(key: String, target: Target) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        targets[key] = target
        if let port = ports[key] { return port }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && Darwin.listen(listener, 50) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard listener >= 0, ok else {
            close(listener)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        Self.thread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    if errno == EBADF || errno == EINVAL { return }
                    usleep(50_000) // e.g. out of descriptors: wait for connections to close
                    continue
                }
                let target = lock.withLock { targets[key]! }
                Self.thread { Self.relay(client, target) }
            }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        ports[key] = port
        return port
    }

    /// Small stacks: the extension has to stay under iOS's 50 MB limit.
    private static func thread(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.stackSize = 128 * 1024
        thread.start()
    }

    /// First address that accepts: some networks refuse single IPs of a server that has several.
    private static func dial(_ target: Target) -> Int32? {
        for host in target.hosts {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(target.port), &hints, &list) == 0 else { continue }
            defer { freeaddrinfo(list) }
            var next = list
            while let info = next?.pointee {
                next = info.ai_next
                let fd = socket(info.ai_family, SOCK_STREAM, 0)
                if fd < 0 { continue }
                set(fd, IPPROTO_TCP, TCP_NODELAY, 1)
                if interface != 0, host != "127.0.0.1", host != "::1" {
                    if info.ai_family == AF_INET6 { set(fd, IPPROTO_IPV6, IPV6_BOUND_IF, Int32(interface)) }
                    else { set(fd, IPPROTO_IP, IP_BOUND_IF, Int32(interface)) }
                }
                // shortcut: a silently dropped IP costs 10 s before the next one; shorten if networks do that.
                set(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, 10)
                if connect(fd, info.ai_addr, info.ai_addrlen) == 0 { return fd }
                close(fd)
            }
        }
        return nil
    }

    private static func set(_ fd: Int32, _ level: Int32, _ option: Int32, _ value: Int32) {
        var value = value
        setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func relay(_ client: Int32, _ target: Target) {
        guard let up = dial(target) else { close(client); return }
        for fd in [client, up] { set(fd, SOL_SOCKET, SO_NOSIGPIPE, 1) } // a closed peer must not kill the tunnel
        defer { close(client); close(up) }
        // Read the whole first TLS record (the ClientHello), even if it arrives split.
        var first = [UInt8](repeating: 0, count: 16384 + 5)
        var n = 0, record = 5
        while n < record {
            let more = first.withUnsafeMutableBytes { read(client, $0.baseAddress! + n, $0.count - n) }
            if more <= 0 { break }
            n += more
            if n >= 5 {
                if first[0] != 0x16 { break }
                record = min(5 + (Int(first[3]) << 8 | Int(first[4])), first.count)
            }
        }
        guard n > 0 else { return }
        if first[0] == 0x16, n >= record {
            for start in stride(from: 5, to: record, by: piece) {
                let end = min(start + piece, record)
                guard send(up, first[0..<3] + [0, UInt8(end - start)] + first[start..<end]) else { return }
                usleep(1000)
            }
            guard n == record || send(up, first[record..<n]) else { return }
        } else {
            guard send(up, first[0..<n]) else { return }
        }
        first = []
        let back = DispatchSemaphore(value: 0)
        thread { pump(up, client); back.signal() }
        pump(client, up)
        back.wait()
    }

    private static func send(_ fd: Int32, _ bytes: some Collection<UInt8>) -> Bool {
        Array(bytes).withUnsafeBytes { writeAll(fd, $0) }
    }

    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        var done = 0
        while done < bytes.count {
            let n = write(fd, bytes.baseAddress! + done, bytes.count - done)
            if n <= 0 { return false }
            done += n
        }
        return true
    }

    private static func pump(_ from: Int32, _ to: Int32) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 16384, alignment: 1)
        defer { buffer.deallocate() }
        while true {
            let n = read(from, buffer.baseAddress, buffer.count)
            if n == 0 { shutdown(to, SHUT_WR); return }
            if n < 0 || !writeAll(to, UnsafeRawBufferPointer(rebasing: buffer[0..<n])) {
                // Broken connection: unblock the other direction too.
                shutdown(from, SHUT_RDWR)
                shutdown(to, SHUT_RDWR)
                return
            }
        }
    }
}
