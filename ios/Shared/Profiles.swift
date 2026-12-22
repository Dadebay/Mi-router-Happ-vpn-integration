import Foundation

enum VpnError: String, LocalizedError {
    case linkNeeded, noServers, crypt5, crypt5Version, subscription, invalidServer, tunnel, vpnPermission

    var errorDescription: String? { NSLocalizedString("error.\(rawValue)", comment: "") }
}

/// A sing-box outbound; its "tag" is the display name.
typealias Outbound = [String: Any]

extension Outbound {
    var tag: String { self["tag"] as? String ?? "" }
}

/// Swift port of android PhoneProfiles.java and the ss:// part of SubscriptionParser.java.
enum Profiles {
    private static let methods: Set = [
        "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
        "aes-128-cfb", "aes-192-cfb", "aes-256-cfb", "aes-128-ctr", "aes-192-ctr", "aes-256-ctr",
        "chacha20-ietf", "salsa20",
    ]

    /// Pasted ss:// / hysteria2:// / vless:// links, base64 lists, https or happ://crypt5 subscriptions.
    static func parseInput(_ input: String, crypt5Keys: [String: String],
                           fetch: (String) async throws -> String) async throws -> [Outbound] {
        let lines = split(input)
        guard !lines.isEmpty else { throw VpnError.linkNeeded }
        var result: [Outbound] = []
        for var line in lines {
            if line.hasPrefix(Crypt5.prefix) { line = try Crypt5.decrypt(line, keys: crypt5Keys) }
            if line.hasPrefix("happ://") { throw VpnError.crypt5Version }
            parseContent(line.hasPrefix("https://") ? try await fetch(line) : line, into: &result)
        }
        guard !result.isEmpty else { throw VpnError.noServers }
        return result
    }

    private static func parseContent(_ text: String, into result: inout [Outbound]) {
        var content = text
        if !content.contains("://") {
            guard let data = Crypt5.base64(content) else { return }
            content = String(decoding: data, as: UTF8.self)
        }
        // One unsupported line (plugin, bad port) must not hide the rest of a subscription.
        // shortcut: VMess/Trojan lines are skipped; add parsers if a subscription needs them.
        for line in split(content) {
            let outbound: Outbound?
            if line.hasPrefix("ss://") { outbound = try? shadowsocks(line) }
            else if line.hasPrefix("hysteria2://") || line.hasPrefix("hy2://") { outbound = try? hysteria2(line) }
            else if line.hasPrefix("vless://") { outbound = try? vless(line) }
            else { outbound = nil }
            if let outbound { add(outbound, to: &result) }
        }
    }

    private static func split(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func shadowsocks(_ text: String) throws -> Outbound {
        var link = text
        // Old form: everything before the name is one base64 block.
        if !link.prefix(while: { $0 != "#" }).contains("@") {
            let end = link.firstIndex { $0 == "#" || $0 == "?" } ?? link.endIndex
            guard let body = Crypt5.base64(String(link[link.index(link.startIndex, offsetBy: 5)..<end])) else {
                throw VpnError.invalidServer
            }
            // The password is decoded again by Link, so a literal "%" has to survive that.
            let plain = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "%", with: "%25")
            link = "ss://" + plain + link[end...]
        }
        let uri = try Link(link)
        guard uri.query["plugin"] == nil, uri.hasPort else { throw VpnError.invalidServer }
        var credentials = uri.user
        if !credentials.contains(":") {
            guard let data = Crypt5.base64(credentials) else { throw VpnError.invalidServer }
            credentials = String(decoding: data, as: UTF8.self)
        }
        let parts = credentials.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, methods.contains(parts[0]), (1...512).contains(parts[1].count) else {
            throw VpnError.invalidServer
        }
        return ["type": "shadowsocks", "tag": name(uri.name.isEmpty ? uri.host : uri.name), "server": uri.host,
                "server_port": uri.port, "method": parts[0], "password": parts[1]]
    }

    static func hysteria2(_ text: String) throws -> Outbound {
        let uri = try Link(text)
        guard (1...512).contains(uri.user.count) else { throw VpnError.invalidServer }
        var outbound: Outbound = [
            "type": "hysteria2", "tag": name(uri.name.isEmpty ? uri.host : uri.name),
            "server": uri.host, "server_port": uri.port, "password": uri.user,
            "tls": ["enabled": true, "server_name": uri.query["sni"] ?? uri.host,
                    "insecure": isTrue(uri.query["insecure"])] as [String: Any],
        ]
        if let obfs = uri.query["obfs-password"], !obfs.isEmpty {
            outbound["obfs"] = ["type": "salamander", "password": obfs]
        }
        return outbound
    }

    /// vless:// with tcp/ws/grpc/httpupgrade over none/tls/reality. xhttp is Xray-only: sing-box lacks it.
    static func vless(_ text: String) throws -> Outbound {
        let uri = try Link(text)
        guard uri.user.range(of: "^[0-9A-Za-z-]{1,64}$", options: .regularExpression) != nil else {
            throw VpnError.invalidServer
        }
        let q = Dictionary(uri.query.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        var outbound: Outbound = ["type": "vless", "tag": name(uri.name.isEmpty ? uri.host : uri.name),
                                  "server": uri.host, "server_port": uri.port, "uuid": uri.user]
        if let flow = q["flow"], !flow.isEmpty { outbound["flow"] = flow }
        let security = q["security"] ?? "none"
        switch security {
        case "none": break
        case "tls", "reality":
            let sni = q["sni"] ?? q["host"] ?? ""
            var tls: [String: Any] = ["enabled": true, "server_name": sni.isEmpty ? uri.host : sni,
                                      "insecure": isTrue(q["allowinsecure"])]
            if let alpn = q["alpn"], !alpn.isEmpty { tls["alpn"] = alpn.components(separatedBy: ",") }
            if let fp = q["fp"], !fp.isEmpty { tls["utls"] = ["enabled": true, "fingerprint": fp] as [String: Any] }
            if security == "reality" {
                tls["reality"] = ["enabled": true, "public_key": q["pbk"] ?? "", "short_id": q["sid"] ?? ""] as [String: Any]
            }
            // Happ's fragment=…,tlshello splits the ClientHello to get past DPI; FragmentRelay does it here.
            if let fragment = q["fragment"], !fragment.isEmpty { tls["fragment"] = true }
            outbound["tls"] = tls
        default: throw VpnError.invalidServer
        }
        let host = q["host"] ?? "", path = q["path"] ?? "/"
        switch q["type"] ?? "tcp" {
        case "tcp":
            guard (q["headertype"] ?? "none") == "none" else { throw VpnError.invalidServer }
        case "ws":
            var ws: [String: Any] = ["type": "ws", "path": path]
            if !host.isEmpty { ws["headers"] = ["Host": host] }
            outbound["transport"] = ws
        case "httpupgrade": outbound["transport"] = ["type": "httpupgrade", "path": path, "host": host]
        case "grpc": outbound["transport"] = ["type": "grpc", "service_name": q["servicename"] ?? ""]
        default: throw VpnError.invalidServer
        }
        return outbound
    }

    /// scheme://user@host:port?query#name, split by hand: URL rejects what real subscriptions
    /// contain (spaces and emoji in names, JSON in "extra").
    private struct Link {
        let user, host, name: String
        let port: Int
        let hasPort: Bool
        var query: [String: String] = [:]

        init(_ link: String) throws {
            guard let scheme = link.range(of: "://") else { throw VpnError.invalidServer }
            var rest = String(link[scheme.upperBound...])
            var name = ""
            if let hash = rest.firstIndex(of: "#") {
                name = Self.decode(rest[rest.index(after: hash)...])
                rest = String(rest[..<hash])
            }
            if let mark = rest.firstIndex(of: "?") {
                for pair in rest[rest.index(after: mark)...].split(separator: "&") {
                    guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { continue }
                    query[String(pair[..<eq])] = Self.decode(pair[pair.index(after: eq)...])
                }
                rest = String(rest[..<mark])
            }
            if rest.hasSuffix("/") { rest.removeLast() }
            var hostPort = rest
            if let at = rest.lastIndex(of: "@") {
                user = Self.decode(rest[..<at])
                hostPort = String(rest[rest.index(after: at)...])
            } else {
                user = ""
            }
            var port = 443, hasPort = false
            if let colon = hostPort.lastIndex(of: ":"), !hostPort[colon...].contains("]") {
                guard let value = Int(hostPort[hostPort.index(after: colon)...]) else { throw VpnError.invalidServer }
                port = value
                hasPort = true
                hostPort = String(hostPort[..<colon])
            }
            host = hostPort.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard host.range(of: "^[A-Za-z0-9.:-]{1,253}$", options: .regularExpression) != nil,
                  host != "127.0.0.1", host != "0.0.0.0", (1...65535).contains(port)
            else { throw VpnError.invalidServer }
            self.port = port
            self.hasPort = hasPort
            self.name = name
        }

        /// A stray "%" in a name or value must not drop the whole server.
        private static func decode(_ value: some StringProtocol) -> String {
            String(value).removingPercentEncoding ?? String(value)
        }
    }

    /// Router export bundled with the vpn app: "path\tjson" lines plus one "nodes\t[...]" line with names.
    static func fromRouter(_ output: String) -> [Outbound] {
        let rows = output.components(separatedBy: .newlines).compactMap { line -> (String, Any)? in
            guard let tab = line.firstIndex(of: "\t"),
                  let json = try? JSONSerialization.jsonObject(with: Data(line[line.index(after: tab)...].utf8))
            else { return nil }
            return (String(line[..<tab]), json)
        }
        var names: [String: String] = [:]
        for node in rows.first(where: { $0.0 == "nodes" })?.1 as? [[String: Any]] ?? [] {
            if let tag = node["tag"] as? String, let name = node["name"] as? String, !name.isEmpty { names[tag] = name }
        }
        var result: [Outbound] = []
        for (path, json) in rows {
            guard let doc = json as? [String: Any] else { continue }
            let tag = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            var outbound: Outbound
            if path.hasPrefix("profiles/") {
                outbound = doc.filter { ["server", "server_port", "method", "password"].contains($0.key) }
                outbound["type"] = "shadowsocks"
            } else if let own = (doc["outbounds"] as? [Outbound])?.first(where: { $0.tag == tag }) {
                // Router files are failover groups: the file's own server is the outbound tagged like the file.
                // Router-only fields would point at tags or interfaces the phone config lacks.
                outbound = own.filter { !["detour", "bind_interface", "routing_mark", "domain_resolver"].contains($0.key) }
            } else { continue }
            outbound["tag"] = name(names[tag] ?? tag)
            add(outbound, to: &result)
        }
        return result
    }

    /// sing-box 1.13 config: TUN in, chosen server (or urltest over all) out.
    static func config(_ profiles: [Outbound], selected: String, logPath: String) throws -> String {
        guard !profiles.isEmpty else { throw VpnError.noServers }
        let tags = profiles.map(\.tag)
        let final = tags.contains(selected) ? selected : "auto"
        let config: [String: Any] = [
            "log": ["level": "warn", "timestamp": true, "output": logPath] as [String: Any],
            "dns": [
                "servers": [
                    // DoH keeps one connection through the proxy; plain TCP DNS opened one per query.
                    ["type": "https", "tag": "remote", "server": "1.1.1.1", "detour": final],
                    ["type": "local", "tag": "local"],
                ],
                "final": "remote",
            ] as [String: Any],
            // No "mtu": sing-box picks the size iOS tunnels handle well.
            "inbounds": [[
                "type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
                "auto_route": true, "stack": "mixed",
            ] as [String: Any]],
            "outbounds": profiles + [
                ["type": "urltest", "tag": "auto", "outbounds": tags,
                 "url": "https://www.gstatic.com/generate_204", "interval": "3m"],
                ["type": "direct", "tag": "direct"],
            ],
            "route": [
                "rules": [
                    ["action": "sniff"],
                    ["protocol": "dns", "action": "hijack-dns"],
                    // QUIC over the proxy stalls Safari/Google/Instagram; refused, they use TCP at once.
                    ["network": "udp", "port": 443, "action": "reject"],
                    ["ip_is_private": true, "outbound": "direct"],
                ] as [[String: Any]],
                "final": final, "auto_detect_interface": true, "default_domain_resolver": "local",
            ] as [String: Any],
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }

    /// Outbounds only, no TUN: used to measure each server's delay. The local-only API has a per-run secret.
    static func pingConfig(_ profiles: [Outbound], port: Int32, secret: String) throws -> String {
        let config: [String: Any] = [
            "log": ["disabled": true],
            "experimental": ["clash_api": ["external_controller": "127.0.0.1:\(port)", "secret": secret]],
            "dns": ["servers": [["type": "local", "tag": "local"]], "final": "local"] as [String: Any],
            "outbounds": profiles + [["type": "direct", "tag": "direct"]],
            "route": ["final": "direct", "auto_detect_interface": true, "default_domain_resolver": "local"] as [String: Any],
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }

    /// Appends with a unique tag; existing same-named entries get " 2", " 3"...
    static func add(_ outbound: Outbound, to list: inout [Outbound]) {
        let used = Set(list.map(\.tag) + ["auto", "direct"])
        var tag = outbound.tag, n = 2
        while used.contains(tag) { tag = "\(outbound.tag) \(n)"; n += 1 }
        var copy = outbound
        copy["tag"] = tag
        list.append(copy)
    }

    private static func isTrue(_ value: String?) -> Bool { value == "1" || value == "true" }

    private static func name(_ value: String) -> String {
        let name = value.replacingOccurrences(of: "[\\x00-\\x1f\\x7f]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Server" : String(name.prefix(80))
    }
}
