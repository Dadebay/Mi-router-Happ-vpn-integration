import CryptoKit
import Libbox
import XCTest

final class CoreTests: XCTestCase {
    private let uuid = "11111111-2222-3333-4444-555555555555"

    private func parse(_ text: String) async throws -> [Outbound] {
        try await Profiles.parseInput("https://provider.example/sub", crypt5Keys: [:]) { _ in text }
    }

    func testMixedSubscriptionSkipsUnsupportedLines() async throws {
        let list = try await parse("""
        ss://aes-128-gcm:pw@ss.example:8388#Atlanta
        vless://uuid@v.example:443?type=xhttp#Skip
        hysteria2://se%2Bcret@hy.example:8443?sni=cdn.example&insecure=1&obfs=salamander&obfs-password=ob#London
        hy2://pw2@hy.example#London
        """)
        XCTAssertEqual(list.map(\.tag), ["Atlanta", "London", "London 2"])
        XCTAssertEqual(list[1]["password"] as? String, "se+cret")
        XCTAssertEqual(list[1]["server_port"] as? Int, 8443)
        XCTAssertEqual((list[1]["tls"] as? [String: Any])?["insecure"] as? Bool, true)
        XCTAssertEqual((list[1]["obfs"] as? [String: Any])?["password"] as? String, "ob")
        XCTAssertEqual(list[2]["server_port"] as? Int, 443)
    }

    func testShadowsocksForms() throws {
        func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
        for link in ["ss://\(b64("aes-256-gcm:p%41:x"))@h.example:1#N", "ss://\(b64("aes-256-gcm:p%41:x@h.example:1"))#N"] {
            let ss = try Profiles.shadowsocks(link)
            XCTAssertEqual(ss["password"] as? String, "p%41:x", link)
            XCTAssertEqual(ss["server"] as? String, "h.example")
            XCTAssertEqual(ss["server_port"] as? Int, 1)
            XCTAssertEqual(ss.tag, "N")
        }
        XCTAssertThrowsError(try Profiles.shadowsocks("ss://rc4:pw@h.example:1"))
        XCTAssertThrowsError(try Profiles.shadowsocks("ss://aes-128-gcm:pw@h.example:1?plugin=obfs"))
    }

    private var vlessLinks: String { """
        vless://\(uuid)@v.example:443?type=ws&security=tls&sni=cdn.example&host=h.example&path=%2Fws&fp=chrome&alpn=h2%2Chttp%2F1.1&allowInsecure=1&fragment=3,1,tlshello#WS
        vless://\(uuid)@r.example:8443?security=reality&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw&sid=ab&fp=chrome&flow=xtls-rprx-vision&sni=www.example.com#Reality
        vless://\(uuid)@[2001:db8::1]:2053?type=ws&security=tls&extra={"a":1}&path=/p#🇩🇪 Germany 1
        """ }

    func testVless() async throws {
        let list = try await parse(Data(vlessLinks.utf8).base64EncodedString())
        XCTAssertEqual(list.map(\.tag), ["WS", "Reality", "🇩🇪 Germany 1"])
        let tls = try XCTUnwrap(list[0]["tls"] as? [String: Any])
        XCTAssertEqual(tls["server_name"] as? String, "cdn.example")
        XCTAssertEqual(tls["alpn"] as? [String], ["h2", "http/1.1"])
        XCTAssertEqual(tls["fragment"] as? Bool, true)
        XCTAssertEqual((list[0]["transport"] as? [String: Any])?["path"] as? String, "/ws")
        XCTAssertEqual(list[1]["flow"] as? String, "xtls-rprx-vision")
        XCTAssertNil(list[1]["transport"])
        XCTAssertEqual(list[2]["server"] as? String, "2001:db8::1")
    }

    func testRouterExport() {
        let list = Profiles.fromRouter("""
        hy2-profiles/hy2-hey-1.json\t{"outbounds":[{"type":"hysteria2","tag":"hy2-hey-2","server":"other.example"},{"type":"hysteria2","tag":"hy2-hey-1","server":"h.example","server_port":443,"password":"p","detour":"wan"}]}
        profiles/ss-00.json\t{"server":"s.example","server_port":8388,"method":"aes-256-gcm","password":"q","local_port":1080}
        nodes\t[{"tag":"ss-00","name":"Miami"},{"tag":"hy2-hey-1","name":"Belgium"}]
        """)
        XCTAssertEqual(list.map(\.tag), ["Belgium", "Miami"])
        XCTAssertEqual(list[0]["server"] as? String, "h.example")
        XCTAssertNil(list[0]["detour"])
        XCTAssertNil(list[1]["local_port"])
    }

    /// The real engine has to accept what we generate, not only our own idea of the format.
    func testSingBoxAcceptsConfig() async throws {
        let list = try await parse(vlessLinks + "\nhy2://pw@hy.example#HY\nss://aes-128-gcm:pw@ss.example:8388#SS")
        for (selected, final) in [("", "auto"), ("HY", "HY"), ("gone", "auto")] {
            let config = try Profiles.config(FragmentRelay().route(list), selected: selected, logPath: "/dev/null")
            let json = try JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any]
            XCTAssertEqual((json?["route"] as? [String: Any])?["final"] as? String, final)
            XCTAssertTrue(config.contains(#""type":"https""#), "DNS not DoH")
            XCTAssertTrue(config.contains(#""action":"reject""#), "QUIC not refused")
            var error: NSError?
            XCTAssertTrue(LibboxCheckConfig(config, &error), error?.localizedDescription ?? "")
        }
    }

    /// Ping engine end to end; the dead server has to report "no answer", not hang or crash.
    func testPingReportsDeadServer() async throws {
        nonisolated(unsafe) var got: [String: Int] = [:]
        try await Pinger.run([["type": "shadowsocks", "tag": "🇩🇪 dead", "server": "127.0.0.1", "server_port": 1,
                               "method": "aes-128-gcm", "password": "p"]]) { got[$0] = $1 }
        XCTAssertEqual(got, ["🇩🇪 dead": -1])
    }

    func testCrypt5() throws {
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                       kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let pkcs1 = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil) as Data?)
        func length(_ n: Int) -> [UInt8] { [0x82, UInt8(n >> 8), UInt8(n & 255)] }
        let pkcs8 = Data([0x30] + length(pkcs1.count + 22) + [2, 1, 0, 0x30, 13, 6, 9, 0x2a, 0x86, 0x48, 0x86, 0xf7, 13, 1, 1, 1, 5, 0, 4]
                         + length(pkcs1.count)) + pkcs1
        let url = "https://provider.example/sub/secret-token"
        for salted in [false, true] {
            let nonce = "0123456789ab"
            let layout = nonce + (salted ? "zzSALTsaltQQzz".prefix(10) : "") // salt is bytes 14..<22
            var secret = (0..<32).map { UInt8($0 * 7) }
            let sealed = try ChaChaPoly.seal(Crypt5.swapPairs(Data(url.utf8).base64EncodedData()),
                                             using: SymmetricKey(data: secret), nonce: .init(data: Data(nonce.utf8)))
            if salted { let salt = Array(layout.utf8); for i in 0..<32 { secret[i] ^= salt[14 + i % 8] } }
            let text = (sealed.ciphertext + sealed.tag).base64EncodedString()
            let wrapped = try XCTUnwrap(SecKeyCreateEncryptedData(
                SecKeyCopyPublicKey(key)!, .rsaEncryptionPKCS1,
                Data(Crypt5.swapPairs(Data(secret).base64EncodedData())) as CFData, nil) as Data?).base64EncodedString()
            var s = Array("abcd\(layout)\(text.count)x\(text)\(wrapped)efgh".utf8)
            for i in stride(from: 0, to: s.count - 3, by: 4) { s.swapAt(i, i + 2); s.swapAt(i + 1, i + 3) }
            let link = Crypt5.prefix + String(decoding: s, as: UTF8.self)
            XCTAssertEqual(try Crypt5.decrypt(link, keys: ["abcdefgh": pkcs8.base64EncodedString()]), url)
            XCTAssertThrowsError(try Crypt5.decrypt(link, keys: [:]))
        }
        XCTAssertThrowsError(try Crypt5.decrypt(Crypt5.prefix + "ab", keys: [:]))
    }

    func testTrafficCountsAndText() throws {
        XCTAssertNil(Traffic(interface: "none0"))
        let before = try XCTUnwrap(Traffic(interface: "lo0"))
        try testFragmentRelay() // sends over loopback
        let after = try XCTUnwrap(Traffic(interface: "lo0"))
        XCTAssertGreaterThan(after.down, before.down)
        XCTAssertEqual(Traffic.speed(5_000_000, 1_000_000, 2).filter(\.isNumber), "2")
        XCTAssertEqual(Traffic.speed(5, nil, 1), Traffic.speed(1, 5, 1), "no history or a reset counter is 0")
    }

    /// ClientHello becomes 3-byte TLS records, later bytes stay as they are, and replies come back.
    func testFragmentRelay() throws {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server) }
        let port = try bindLoopback(server)
        let received = expectation(description: "server")
        nonisolated(unsafe) var hello: [UInt8] = [], records = 0, tail = ""
        Thread.detachNewThread {
            let peer = accept(server, nil, nil)
            while hello.count < 30 {
                let head = Self.read(peer, 5)
                guard head.count == 5, head[0] == 0x16, head[4] <= 3 else { break }
                hello += Self.read(peer, Int(head[4]))
                records += 1
            }
            tail = String(decoding: Self.read(peer, 4), as: UTF8.self)
            write(peer, "pong", 4)
            close(peer)
            received.fulfill()
        }
        let routed = try FragmentRelay().route([
            ["tag": "refused", "server": "::1", "server_port": port, "tls": ["enabled": true, "fragment": true] as [String: Any]],
            ["tag": "open", "server": "127.0.0.1", "server_port": port, "tls": ["enabled": true, "fragment": true] as [String: Any]],
            ["tag": "plain", "server": "b.example", "server_port": 443],
        ])
        XCTAssertEqual(routed[2]["server"] as? String, "b.example")
        XCTAssertNil((routed[0]["tls"] as? [String: Any])?["fragment"])
        // "::1" refuses, so the relay has to fall back to the same server's other address.
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        var address = loopback(try XCTUnwrap(routed[0]["server_port"] as? Int))
        XCTAssertEqual(withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, 16) }
        }, 0)
        let text = "0123456789abcdefghijklmnopqrst"
        let packet = [0x16, 3, 1, 0, 30] + Array((text + "tail").utf8)
        XCTAssertEqual(write(client, packet, packet.count), packet.count)
        wait(for: [received], timeout: 10)
        XCTAssertEqual(String(decoding: Self.read(client, 4), as: UTF8.self), "pong")
        XCTAssertEqual(String(decoding: hello, as: UTF8.self), text)
        XCTAssertEqual(records, 10)
        XCTAssertEqual(tail, "tail")
    }

    private static func read(_ fd: Int32, _ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        var byte: UInt8 = 0
        while out.count < count, Darwin.read(fd, &byte, 1) == 1 { out.append(byte) }
        return out
    }

    private func loopback(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        return address
    }

    private func bindLoopback(_ fd: Int32) throws -> Int {
        var address = loopback(0), size = socklen_t(16)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 5) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        XCTAssertTrue(ok)
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
