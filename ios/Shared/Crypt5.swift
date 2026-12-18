import CryptoKit
import Foundation
import Security

/// happ://crypt5/... -> the plain subscription URL. Swift port of android Crypt5.java.
enum Crypt5 {
    static let prefix = "happ://crypt5/"

    /// keys: marker -> base64 PKCS#8 RSA private key (crypt5-keys.json).
    static func decrypt(_ link: String, keys: [String: String]) throws -> String {
        var s = Array(link.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(prefix.count).utf8)
        // ABCD -> CDAB per complete 4-byte block (self-inverse)
        for i in stride(from: 0, to: s.count - 3, by: 4) { s.swapAt(i, i + 2); s.swapAt(i + 1, i + 3) }
        guard s.count >= 30 else { throw VpnError.crypt5 }
        let marker = String(decoding: s.prefix(4) + s.suffix(4), as: UTF8.self)
        guard let encoded = keys[marker], let key = privateKey(encoded) else { throw VpnError.crypt5Version }
        let body = Array(s[4..<(s.count - 4)])
        let preferSalted = body.count > 12 && !digit(body[12])
        for salted in [preferSalted, !preferSalted] {
            // Try the other layout when one fails; both failing means a damaged or unknown link.
            if let url = open(body, salted: salted, key: key) { return url }
        }
        throw VpnError.crypt5
    }

    private static func open(_ body: [UInt8], salted: Bool, key: SecKey) -> String? {
        let start = salted ? 22 : 12
        guard body.count > start else { return nil }
        let digits = body[start...].prefix(while: digit)
        guard let length = Int(String(decoding: digits, as: UTF8.self)), length <= body.count else { return nil }
        let from = digits.endIndex + 1
        guard from + length <= body.count,
              let rsaPart = base64(body[(from + length)...]),
              let keyText = SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, rsaPart as CFData, nil) as Data?,
              var value = base64(swapPairs(keyText)).map(Array.init), value.count == 32,
              let sealed = base64(body[from..<(from + length)])
        else { return nil }
        if salted { for i in 0..<32 { value[i] ^= body[14 + i % 8] } }
        guard let box = try? ChaChaPoly.SealedBox(combined: Data(body[0..<12]) + sealed),
              let inner = try? ChaChaPoly.open(box, using: SymmetricKey(data: value)),
              let url = base64(swapPairs(inner)) else { return nil }
        return String(data: url, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Security.framework wants PKCS#1, so the fixed 26-byte PKCS#8 wrapper is cut off.
    private static func privateKey(_ encoded: String) -> SecKey? {
        guard let der = Data(base64Encoded: encoded), der.count > 30, der[22] == 0x04, der[26] == 0x30 else { return nil }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        return SecKeyCreateWithData(Data(der.dropFirst(26)) as CFData, attributes as CFDictionary, nil)
    }

    private static func digit(_ b: UInt8) -> Bool { (48...57).contains(b) }

    static func swapPairs(_ data: some Sequence<UInt8>) -> [UInt8] {
        var out = Array(data)
        for i in stride(from: 0, to: out.count - 1, by: 2) { out.swapAt(i, i + 1) }
        return out
    }

    static func base64(_ bytes: some Sequence<UInt8>) -> Data? { base64(String(decoding: Array(bytes), as: UTF8.self)) }

    /// Standard or URL-safe base64, padding and line breaks optional.
    static func base64(_ text: String) -> Data? {
        var value = text.filter { !$0.isWhitespace && $0 != "=" }
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        return Data(base64Encoded: value)
    }
}
