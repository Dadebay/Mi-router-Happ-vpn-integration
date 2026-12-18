import Foundation

/// Servers and the chosen one, shared between the app and the tunnel extension.
enum Store {
    /// "group." + the app's bundle id, from Info.plist so signing with another team needs one setting.
    static let container: URL = {
        let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String ?? ""
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            fatalError("App group \(group) is missing from the signature")
        }
        return url
    }()

    private static var file: URL { container.appendingPathComponent("servers.json") }
    static var log: URL { container.appendingPathComponent("sing-box.log") }

    static func load() -> (profiles: [Outbound], selected: String) {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], "") }
        return (saved["profiles"] as? [Outbound] ?? [], saved["selected"] as? String ?? "")
    }

    static func save(_ profiles: [Outbound], selected: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["profiles": profiles, "selected": selected] as [String: Any])
        // Holds server passwords: encrypted by iOS until the first unlock, and kept out of backups.
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
