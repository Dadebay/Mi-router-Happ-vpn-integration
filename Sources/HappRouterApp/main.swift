import SwiftUI
import Combine
import Security
import CoreText
import AppKit

private enum AppFont {
    static func regular(_ size: CGFloat) -> Font { .custom("Gilroy-Regular", size: size) }
    static func medium(_ size: CGFloat) -> Font { .custom("Gilroy-Medium", size: size) }
    static func semiBold(_ size: CGFloat) -> Font { .custom("Gilroy-SemiBold", size: size) }
    static func bold(_ size: CGFloat) -> Font { .custom("Gilroy-Bold", size: size) }
    static func display(_ size: CGFloat) -> Font { .custom("Gilroy-Extrabold", size: size) }
}

private struct ByteCounter: Decodable {
    let rx: Int64?
    let tx: Int64?
}

private struct Device: Decodable, Identifiable {
    let mac: String
    let ip: String?
    let name: String?
    let type: String?
    let uploaded: Int64?
    let downloaded: Int64?
    let wifiLinkMbps: Double?
    let wifiSignalDbm: Int?
    let uploadToday: Int64?
    let downloadToday: Int64?
    var id: String { mac }
}

private struct Node: Decodable, Identifiable {
    let tag: String
    let name: String
    let address: String?
    let country: String?
    let `protocol`: String?
    let alive: Bool?
    let delay: Double?
    let lastTry: Int?
    let configured: Bool?
    var id: String { tag }
}

private struct BackupInfo: Decodable, Identifiable {
    let date: String
    let size: Int
    var id: String { date }
}

private struct RouterStatus: Decodable {
    let ok: Bool
    let vpnRunning: Bool
    let uptimeSeconds: Double
    let cpuPercent: Double?
    let memoryUsedBytes: Int64?
    let memoryTotalBytes: Int64?
    let wifi: ByteCounter
    let wan: ByteCounter
    let wanUp: Bool?
    let wanIPv4: String?
    let vpnBytes: ByteCounter?
    let devices: [Device]
    let blockedMACs: [String]
    let wifiDownloadToday: Int64
    let nodes: [Node]
    let best: String
    let fallback: Bool
    let activeOutbound: String
    let singBackend: Bool?
    let autoGroup: [String]?
    let selectionMode: String?
    let metricsAvailable: Bool
    let expiresAt: Int
    let mode: String
    let updatedAt: Int
}

private struct BackendResult: Decodable {
    let ok: Bool
    let error: String?
    let exitIP: String?
    let tag: String?
    let count: Int?
    let nodes: [Node]?
    let note: String?
    let logs: String?
    let backups: [BackupInfo]?
}

private enum Backend {
    static func run(_ command: String, input: String? = nil, expires: Int? = nil,
                    tag: String? = nil, mac: String? = nil, date: String? = nil) throws -> Data {
        let script: URL
        if let resource = Bundle.main.resourceURL?.appendingPathComponent("routerctl.py"),
           FileManager.default.fileExists(atPath: resource.path) {
            script = resource
        } else {
            script = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Scripts/routerctl.py")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        var arguments = [script.path, command]
        if input != nil { arguments += ["--url", "-"] }
        if let expires { arguments += ["--expires", String(expires)] }
        if let tag { arguments += ["--tag", tag] }
        if let mac { arguments += ["--mac", mac] }
        if let date { arguments += ["--date", date] }
        process.arguments = arguments
        let hwid = (UserDefaults.standard.string(forKey: "hwidOverride") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !hwid.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(["HAPP_HWID": hwid]) { $1 }
        }
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        if let input {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try? pipe.fileHandleForWriting.close()
        } else {
            try process.run()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if data.isEmpty {
            throw NSError(domain: "HappRouter", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey:
                            String(data: errorData, encoding: .utf8) ?? "Router yanıt vermedi."])
        }
        return data
    }
}

private enum DeviceHWID {
    // Same value routerctl.py sends as x-hwid when fetching subscriptions.
    static let value: String = {
        guard let data = try? Backend.run("hwid"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["hwid"] as? String else { return "—" }
        return id
    }()
}

private enum SecretStore {
    private static let service = "HappRouter.subscription"
    private static let additionalService = "HappRouter.additionalSubscription"
    private static let backupService = "HappRouter.backupSubscription"
    // Plain 0600 files instead of Keychain: ad-hoc signed builds re-trigger the Keychain password prompt.
    private static func file(_ service: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HappRouter/\(service)")
    }
    private static func read(service: String) -> String {
        (try? String(contentsOf: file(service), encoding: .utf8)) ?? ""
    }
    private static func write(_ value: String, service: String) {
        let url = file(service)
        if value.isEmpty { try? FileManager.default.removeItem(at: url); return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? Data(value.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func read() -> String { read(service: service) }
    static func readAdditional() -> String { read(service: additionalService) }
    static func readBackup() -> String { read(service: backupService) }
    static func write(_ value: String) { write(value, service: service) }
    static func writeAdditional(_ value: String) { write(value, service: additionalService) }
    static func writeBackup(_ value: String) { write(value, service: backupService) }
}

private enum Tone {
    case info, success, warning, error

    var color: Color {
        switch self {
        case .info: .secondary
        case .success: Theme.accent
        case .warning: .orange
        case .error: .red
        }
    }
    var symbol: String {
        switch self {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }
}

private enum HelperUpdateState {
    case idle
    case running
    case success(String)
    case failure(String)
}

@MainActor
private final class DashboardModel: ObservableObject {
    @Published var status: RouterStatus?
    @Published var previewNodes: [Node] = []
    @Published var selectedNodeTag = ""
    @Published var candidateExitIP: String?
    @Published var candidateError: String?
    @Published var profileError: String?
    @Published var subscription = SecretStore.read()
    @Published var additionalSubscription = SecretStore.readAdditional()
    @Published var backupSubscription = SecretStore.readBackup()
    @Published var showSubscription = false
    @Published var busy = false
    @Published var message = "Router bağlantısı kontrol ediliyor…"
    @Published var tone: Tone = .info
    @Published var reachable: Bool?
    @Published var lastRefresh: Date?
    @Published var exitIP: String?
    @Published var exitError: String?
    @Published var exitChecking = false
    @Published var exitTestedAt: Date?
    @Published var logs = ""
    @Published var logBusy = false
    @Published var backups: [BackupInfo] = []
    @Published var selectedBackupDate = ""
    @Published var backupLog = ""
    @Published var backupLogDate = ""
    @Published var backupBusy = false
    @Published var serverActionError: String?
    private var exitProbeKey: String?
    @Published var helperUpdate: HelperUpdateState = .idle
    @Published var deviceRates: [String: Double] = [:]
    @Published var expiration = Calendar.current.date(byAdding: .day, value: 30, to: Date()) ?? Date()
    private var refreshing = false
    private var expiryLoaded = false
    private var previousDevices: [String: (bytes: Int64, at: Date)] = [:]

    var expiryEpoch: Int {
        Int((Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: expiration) ?? expiration).timeIntervalSince1970)
    }

    var profileInput: String {
        let primary = subscription.trimmingCharacters(in: .whitespacesAndNewlines)
        let additional = additionalSubscription.trimmingCharacters(in: .whitespacesAndNewlines)
        if primary.isEmpty { return "" }
        return additional.isEmpty ? primary : primary + "\n" + additional
    }

    private func saveProfiles() {
        SecretStore.write(subscription.trimmingCharacters(in: .whitespacesAndNewlines))
        SecretStore.writeAdditional(additionalSubscription.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func notify(_ text: String, _ tone: Tone = .info) {
        message = text
        self.tone = tone
    }

    func refresh() {
        guard !busy && !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let data = try await Task.detached(priority: .utility) { try Backend.run("status") }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                guard result.ok else {
                    reachable = false
                    exitIP = nil
                    exitProbeKey = nil
                    notify(result.error ?? "Router durumu okunamadı", .error)
                    return
                }
                let newStatus = try JSONDecoder().decode(RouterStatus.self, from: data)
                let now = Date()
                for device in newStatus.devices {
                    guard let received = device.downloaded else { continue }
                    if let previous = previousDevices[device.mac] {
                        let interval = now.timeIntervalSince(previous.at)
                        if interval > 0 && received >= previous.bytes {
                            deviceRates[device.mac] = Double(received - previous.bytes) / interval
                        }
                    }
                    previousDevices[device.mac] = (received, now)
                }
                if status?.activeOutbound != newStatus.activeOutbound ||
                    status?.mode != newStatus.mode || status?.wanIPv4 != newStatus.wanIPv4 {
                    exitIP = nil
                    exitError = nil
                    exitTestedAt = nil
                    exitProbeKey = nil
                }
                status = newStatus
                reachable = true
                lastRefresh = now
                if !expiryLoaded && newStatus.expiresAt > 0 {
                    expiration = Date(timeIntervalSince1970: TimeInterval(newStatus.expiresAt))
                    expiryLoaded = true
                }
                if newStatus.mode == "direct" {
                    notify("Normal internet paylaşılıyor", .info)
                } else if newStatus.wanUp == false {
                    notify("WAN bağlantısı hazır değil", .warning)
                } else if newStatus.vpnRunning {
                    notify("Router çalışıyor", .success)
                } else {
                    notify("VPN başlatılıyor", .warning)
                }
            } catch {
                reachable = false
                exitIP = nil
                exitProbeKey = nil
                notify("Router'a bağlanılamadı: \(String(reflecting: error))", .error)
            }
        }
    }

    func measureExitIfNeeded() {
        guard let status, status.mode == "vpn", status.vpnRunning,
              status.wanUp != false else { return }
        let key = status.activeOutbound
        guard exitProbeKey != key, !exitChecking else { return }
        test(automatic: true)
    }

    func test(automatic: Bool = false) {
        guard !exitChecking, let status, status.vpnRunning else { return }
        exitProbeKey = status.activeOutbound
        exitChecking = true
        exitIP = nil
        exitError = nil
        exitTestedAt = nil
        if !automatic { notify("VPN çıkış IPv4 adresi ölçülüyor…") }
        Task {
            defer { exitChecking = false }
            do {
                let data = try await Task.detached(priority: .utility) { try Backend.run("test") }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    exitIP = result.exitIP
                    exitTestedAt = Date()
                    if !automatic { notify("VPN çıkış IPv4 adresi doğrulandı", .success) }
                } else {
                    exitError = result.error ?? "VPN çıkışı doğrulanamadı."
                    if !automatic {
                        notify(exitError!, .error)
                        loadLogs()
                    }
                }
            } catch {
                exitError = error.localizedDescription
                if !automatic {
                    notify(error.localizedDescription, .error)
                    loadLogs()
                }
            }
        }
    }

    func selectNode(_ tag: String? = nil) {
        guard !busy else { return }
        busy = true
        serverActionError = nil
        notify(tag == nil ? "Sunucular taranıyor, en hızlısı seçilecek (birkaç dakika)…" : "Seçilen sunucu test ediliyor…")
        Task {
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run(tag == nil ? "auto-node" : "select-node", tag: tag)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    notify(result.note ?? "Sunucu seçimi güncellendi", .success)
                } else {
                    let detail = result.error ?? "Sunucu değiştirilemedi."
                    serverActionError = detail
                    notify(detail, .error)
                }
            } catch {
                serverActionError = error.localizedDescription
                notify(error.localizedDescription, .error)
            }
            busy = false
            refresh()
        }
    }

    func restartVPN() {
        guard !busy else { return }
        busy = true
        serverActionError = nil
        notify("Router VPN yeniden başlatılıyor (1-2 dakika)…")
        Task {
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("restart-vpn")
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    notify(result.note ?? "Router VPN yeniden başlatıldı", .success)
                } else {
                    let detail = result.error ?? "VPN yeniden başlatılamadı."
                    serverActionError = detail
                    notify(detail, .error)
                }
            } catch {
                serverActionError = error.localizedDescription
                notify(error.localizedDescription, .error)
            }
            busy = false
            refresh()
        }
    }

    func appendBackup() {
        let source = backupSubscription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !busy else { return }
        busy = true
        serverActionError = nil
        notify("Yeni abonelikte router üzerinden çalışan yedek aranıyor…")
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("append-backup", input: source)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    SecretStore.writeBackup(source)
                    notify(result.note ?? "Yedek sunucu eklendi", .success)
                    busy = false
                    refresh()
                } else {
                    let detail = result.error ?? "Yedek eklenemedi."
                    serverActionError = detail
                    notify(detail, .error)
                }
            } catch {
                serverActionError = error.localizedDescription
                notify(error.localizedDescription, .error)
            }
        }
    }

    func install() {
        busy = true
        helperUpdate = .running
        notify("Router yardımcıları kuruluyor…")
        Task {
            do {
                let data = try await Task.detached(priority: .utility) { try Backend.run("install") }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                let detail = result.note ?? result.error ?? "Güncelleme tamamlanamadı"
                helperUpdate = result.ok ? .success(detail) : .failure(detail)
                notify(detail, result.ok ? .success : .error)
                busy = false
                if result.ok { refresh() } else { loadLogs() }
            } catch {
                helperUpdate = .failure(error.localizedDescription)
                notify(error.localizedDescription, .error)
                busy = false
                loadLogs()
            }
        }
    }

    func loadLogs() {
        guard !logBusy else { return }
        logBusy = true
        Task {
            defer { logBusy = false }
            do {
                let data = try await Task.detached(priority: .utility) { try Backend.run("logs") }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                logs = result.logs ?? result.error ?? "Günlük bulunamadı"
            } catch { logs = error.localizedDescription }
        }
    }

    private func updateBackups(_ entries: [BackupInfo]) {
        backups = entries
        if !entries.contains(where: { $0.date == selectedBackupDate }) {
            selectedBackupDate = entries.first?.date ?? ""
        }
    }

    func loadBackups() {
        guard !backupBusy else { return }
        backupBusy = true
        Task {
            defer { backupBusy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("backup-list")
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    updateBackups(result.backups ?? [])
                } else {
                    notify(result.error ?? "Yedekler okunamadı", .error)
                }
            } catch { notify(error.localizedDescription, .error) }
        }
    }

    func createBackup() {
        guard !backupBusy else { return }
        backupBusy = true
        Task {
            defer { backupBusy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("backup-now")
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    updateBackups(result.backups ?? [])
                    notify(result.note ?? "Tanı yedeği oluşturuldu", .success)
                } else {
                    notify(result.error ?? "Yedek oluşturulamadı", .error)
                }
            } catch { notify(error.localizedDescription, .error) }
        }
    }

    func openBackup(export: Bool = false) {
        let day = selectedBackupDate
        guard !day.isEmpty, !backupBusy else { return }
        backupBusy = true
        Task {
            defer { backupBusy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("backup-read", date: day)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                guard result.ok, let text = result.logs else {
                    notify(result.error ?? "Yedek günlüğü okunamadı", .error)
                    return
                }
                if export {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "HappRouter-tani-\(day).txt"
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        try text.write(to: url, atomically: true, encoding: .utf8)
                        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                               ofItemAtPath: url.path)
                        notify("Tanı günlüğü kaydedildi", .success)
                    }
                } else {
                    backupLog = text
                    backupLogDate = day
                }
            } catch { notify(error.localizedDescription, .error) }
        }
    }

    func preview() {
        let profile = profileInput
        guard !profile.isEmpty else { notify("Sunucu profilini girin", .warning); return }
        busy = true
        previewNodes = []
        selectedNodeTag = ""
        candidateExitIP = nil
        candidateError = nil
        profileError = nil
        notify("Sunucu profilleri okunuyor…")
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) { try Backend.run("preview", input: profile) }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                guard profileInput == profile else { return }
                if result.ok {
                    previewNodes = result.nodes ?? []
                    selectedNodeTag = ""
                    candidateExitIP = nil
                    candidateError = nil
                    profileError = nil
                    saveProfiles()
                    notify("\(result.count ?? 0) sunucu getirildi. En uygun bağlantıyı test edin.", .info)
                } else {
                    profileError = result.error ?? "Profil okunamadı"
                    notify(profileError!, .error)
                }
            } catch {
                profileError = error.localizedDescription
                notify(profileError!, .error)
            }
        }
    }

    func probeProfile() {
        let profile = profileInput
        guard !profile.isEmpty, !previewNodes.isEmpty, !busy else { return }
        busy = true
        selectedNodeTag = ""
        candidateExitIP = nil
        candidateError = nil
        notify("Sunucular ölçülüyor; en uygun VPN çıkışı doğrulanıyor…")
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("profile-test", input: profile)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                guard profileInput == profile else { return }
                if result.ok, let tag = result.tag, let ip = result.exitIP {
                    selectedNodeTag = tag
                    candidateExitIP = ip
                    notify("En uygun çalışan sunucu bulundu. Çıkış IP: \(ip)", .success)
                } else {
                    let message = result.error ?? "Yeni sunucu test edilemedi."
                    candidateError = message
                    notify(message, .error)
                }
            } catch {
                guard profileInput == profile else { return }
                let message = error.localizedDescription
                candidateError = message
                notify(message, .error)
            }
        }
    }

    func apply() {
        let profile = profileInput
        guard !busy else { return }
        guard !profile.isEmpty else { notify("Sunucu profilini girin", .warning); return }
        busy = true
        profileError = nil
        notify("Tüm sunucular router'a kaydediliyor; en uygun bağlantı yeniden doğrulanıyor…")
        Task {
            defer { busy = false }
            do {
                let expiry = expiryEpoch
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("apply", input: profile, expires: expiry)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    saveProfiles()
                    profileError = nil
                    exitIP = result.exitIP
                    exitError = nil
                    exitTestedAt = Date()
                    exitProbeKey = result.tag
                    notify("\(result.count ?? 0) sunucu kaydedildi. VPN çıkış IP: \(result.exitIP ?? "doğrulandı")", .success)
                    previewNodes = []
                    selectedNodeTag = ""
                    candidateExitIP = nil
                    candidateError = nil
                    busy = false
                    refresh()
                } else {
                    profileError = result.error ?? "Kurulum başarısız"
                    notify(profileError!, .error)
                }
            } catch {
                profileError = error.localizedDescription
                notify(profileError!, .error)
            }
        }
    }

    func pasteProfile(additional: Bool = false) {
        guard let value = NSPasteboard.general.string(forType: .string), !value.isEmpty else {
            notify("Panoda metin bulunamadı", .warning)
            return
        }
        if additional { additionalSubscription = value } else { subscription = value }
        previewNodes = []
        selectedNodeTag = ""
        profileError = nil
        notify("Adres yapıştırıldı. Şimdi sunucuları getirin.")
    }

    func saveExpiry() {
        let expiry = expiryEpoch
        busy = true
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run("expiry", expires: expiry)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    notify("Bitiş tarihi router'a kaydedildi", .success)
                } else {
                    notify(result.error ?? "Tarih kaydedilemedi", .error)
                }
                refresh()
            } catch { notify(error.localizedDescription, .error) }
        }
    }

    func changeMode(_ mode: String) {
        guard !busy, mode == "vpn" || mode == "direct" else { return }
        busy = true
        notify("Router internet modu değiştiriliyor…")
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run(mode == "vpn" ? "mode-vpn" : "mode-direct")
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    notify(mode == "vpn" ? "VPN modu açıldı" : "Normal internet paylaşımı açıldı", .success)
                    busy = false
                    refresh()
                } else {
                    notify(result.error ?? "Mod değiştirilemedi", .error)
                }
            } catch { notify(error.localizedDescription, .error) }
        }
    }

    func setDeviceBlocked(_ mac: String, blocked: Bool) {
        busy = true
        notify(blocked ? "Cihazın interneti engelleniyor…" : "Cihaz engeli kaldırılıyor…")
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Backend.run(blocked ? "block-device" : "unblock-device", mac: mac)
                }.value
                let result = try JSONDecoder().decode(BackendResult.self, from: data)
                if result.ok {
                    notify(result.note ?? "Cihaz ayarı kaydedildi", .success)
                    busy = false
                    refresh()
                } else {
                    notify(result.error ?? "Cihaz ayarı değiştirilemedi", .error)
                }
            } catch {
                notify(error.localizedDescription, .error)
            }
        }
    }
}

// MARK: - Biçimlendirme

private func bytes(_ value: Int64?) -> String {
    guard let value else { return "—" }
    let formatter = ByteCountFormatter()
    formatter.countStyle = .binary
    formatter.allowedUnits = [.useMB, .useGB, .useTB]
    return formatter.string(fromByteCount: value)
}

private func rate(_ value: Double?) -> String {
    guard let value else { return "Ölçülüyor" }
    if value >= 1_048_576 { return String(format: "%.1f MB/sn", value / 1_048_576) }
    return String(format: "%.0f KB/sn", value / 1024)
}

// MARK: - Ortak bileşenler

private enum Theme {
    static let accent = Color(red: 0.16, green: 0.39, blue: 0.93)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let stroke = Color.primary.opacity(0.08)
}

private struct AppActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = Theme.accent
    var prominent = false
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppFont.semiBold(12))
            .foregroundStyle(isEnabled ? (prominent ? Color.white :
                                          destructive ? tint : Color.primary) : Color.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(isEnabled ? (prominent ? tint : tint.opacity(0.10))
                                  : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .stroke(isEnabled ? tint.opacity(prominent ? 0 : 0.18) : Theme.stroke))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Başlıklı, açıklamalı kart. Tüm sayfalar aynı görsel dili kullanır.
private struct Card<Content: View, Accessory: View>: View {
    let title: String?
    let subtitle: String?
    let symbol: String?
    let accessory: Accessory
    let content: Content

    init(_ title: String? = nil, subtitle: String? = nil, symbol: String? = nil,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if title != nil || subtitle != nil {
                HStack(alignment: .top, spacing: 10) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 30, height: 30)
                            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if let title { Text(title).font(AppFont.bold(16)) }
                        if let subtitle {
                            Text(subtitle).font(AppFont.regular(12)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    accessory
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let caption: String
    let symbol: String
    var tint: Color = Theme.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.13), in: Circle())
                Text(title).font(AppFont.medium(12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(value)
                .font(AppFont.bold(24))
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(caption.isEmpty ? " " : caption)
                .font(AppFont.regular(11)).foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: 14, alignment: .leading)
                .opacity(caption.isEmpty ? 0 : 1)
                .accessibilityHidden(caption.isEmpty)
        }
        .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }
}

private struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(AppFont.semiBold(11))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.13), in: Capsule())
    }
}

private struct InfoRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(AppFont.medium(13)).foregroundStyle(valueColor).textSelection(.enabled)
        }
        .font(AppFont.regular(13))
    }
}

private struct StepHeader: View {
    let number: Int
    let title: String
    let done: Bool
    let active: Bool
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(done || active ? Theme.accent : Color.secondary.opacity(0.25))
                if done {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                } else {
                    Text("\(number)").font(AppFont.bold(12))
                        .foregroundStyle(active ? .white : .secondary)
                }
            }
            .frame(width: 24, height: 24)
            Text(title).font(AppFont.semiBold(14))
                .foregroundStyle(active || done ? .primary : .secondary)
        }
    }
}

private enum HealthState {
    case good, warn, bad, unknown
    var color: Color {
        switch self {
        case .good: Theme.accent
        case .warn: .orange
        case .bad: .red
        case .unknown: .secondary
        }
    }
    var symbol: String {
        switch self {
        case .good: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .bad: "xmark.circle.fill"
        case .unknown: "circle.dotted"
        }
    }
}

private struct HealthRow: View {
    let state: HealthState
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: state.symbol).foregroundStyle(state.color).frame(width: 20)
            Text(title).font(AppFont.semiBold(13))
            Spacer(minLength: 12)
            Text(detail).font(AppFont.regular(12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Router modunu seçmek için büyük, tıklanabilir kart.
private struct ModeCard: View {
    let title: String
    let symbol: String
    let tint: Color
    let selected: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(AppFont.bold(15))
                    Text(selected ? "Açık" : "Seç")
                        .font(AppFont.semiBold(11))
                        .foregroundStyle(selected ? tint : .secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(selected ? tint : .secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
            .padding(16)
            .background(selected ? tint.opacity(0.08) : Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(selected ? tint.opacity(0.6) : Theme.stroke, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!(disabled || selected))
        .opacity(disabled && !selected ? 0.5 : 1)
    }
}

// MARK: - Sayfalar

private enum AppPage: String, CaseIterable, Identifiable {
    case overview, vpn, router, devices, diagnostics
    var id: Self { self }
    var title: String {
        switch self {
        case .overview: "Genel Bakış"
        case .vpn: "VPN Ayarları"
        case .router: "Router"
        case .devices: "Cihazlar"
        case .diagnostics: "Tanı ve Günlükler"
        }
    }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .vpn: "shield"
        case .router: "wifi.router"
        case .devices: "laptopcomputer.and.iphone"
        case .diagnostics: "stethoscope"
        }
    }
    var subtitle: String {
        switch self {
        case .overview: "Her şeyin özeti. Bir kutuya tıklayınca ayrıntısı açılır."
        case .vpn: "Etkin sunucu, çalışan sunucular ve abonelik."
        case .router: "İnternet modu, router sağlığı ve trafik."
        case .devices: "Bağlı cihazlar, bugünkü kullanım ve engelleme."
        case .diagnostics: "Sorun olduğunda: bağlantı denetimi, rapor ve günlükler."
        }
    }
}

private struct ContentView: View {
    @StateObject private var model = DashboardModel()
    @AppStorage("HappRouterAppearance") private var appearance = "system"
    @AppStorage("hwidOverride") private var hwidOverride = ""
    @State private var selectedPage: AppPage? = .overview
    @State private var confirmDirect = false
    @State private var showHelpersSheet = false
    @State private var showServerHelp = false
    @State private var showSetup = false
    private let timer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()
    private let grid3 = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)
    private let grid4 = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    private var page: AppPage { selectedPage ?? .overview }
    private var isDirect: Bool { model.status?.mode == "direct" }
    private var vpnRunning: Bool { model.status?.vpnRunning == true }
    /// sing-box arka ucu: ms, sunucu üzerinden yapılan tam deneme isteğinin süresi (TCP ping değil).
    private var slowProbe: Bool { model.status?.singBackend == true }
    private var nodes: [Node] { model.status?.nodes ?? [] }
    private var aliveNodes: [Node] {
        nodes.filter { $0.alive == true }.sorted { ($0.delay ?? .infinity) < ($1.delay ?? .infinity) }
    }
    private var activeNode: Node? { nodes.first { $0.tag == model.status?.activeOutbound } }
    private var selectionText: String {
        switch model.status?.selectionMode {
        case "manual": "Elle seçildi"
        case "unavailable": "Seçim kapalı"
        default: "Otomatik seçim"
        }
    }
    private var isAutoGroup: Bool { model.status?.activeOutbound == "auto" }
    private var activeServerName: String {
        if isDirect { return "Kullanılmıyor" }
        if isAutoGroup { return "Otomatik grup · \(model.status?.autoGroup?.count ?? 0) sunucu" }
        return activeNode?.name ?? (model.status == nil ? "—" : "Bilinmiyor")
    }
    private var activeServerCaption: String {
        if isDirect { return "Normal internet açık" }
        if isAutoGroup { return "En hızlısını kullanır, düşeni kendisi değiştirir" }
        guard let delay = activeNode?.delay else { return selectionText }
        return "\(Int(delay)) ms · \(selectionText)"
    }
    private var vpnExitText: String {
        if isDirect { return "Normal internet" }
        if let ip = model.exitIP { return ip }
        if model.exitChecking { return "Ölçülüyor…" }
        if model.exitError != nil { return "Doğrulanamadı" }
        return vpnRunning ? "Henüz ölçülmedi" : "VPN kapalı"
    }
    private var vpnExitDetail: String {
        if isDirect { return "VPN çıkışı kullanılmıyor." }
        if let date = model.exitTestedAt {
            return "Son ölçüm: \(date.formatted(date: .omitted, time: .shortened))"
        }
        return model.exitError ?? "Router üzerinden IPv4 çıkışı ölçülür."
    }

    private func latencyTint(_ ms: Double) -> Color {
        let (fast, ok): (Double, Double) = slowProbe ? (1500, 3000) : (150, 400)
        return ms < fast ? .green : (ms < ok ? .orange : .red)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    pageHeader
                    switch page {
                    case .overview: overviewPage
                    case .vpn: vpnPage
                    case .router: routerPage
                    case .devices: devicesPage
                    case .diagnostics: diagnosticsPage
                    }
                }
                .frame(maxWidth: 980, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .ignoresSafeArea(.container, edges: .top)
            .buttonStyle(AppActionButtonStyle())
            .background(Color(nsColor: .windowBackgroundColor))
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
        }
        .frame(minWidth: 960, minHeight: 680)
        .font(AppFont.regular(14))
        .tint(Theme.accent)
        .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
        .onAppear { model.refresh() }
        .onReceive(timer) { _ in model.refresh() }
        .onChange(of: model.status?.updatedAt) { _, _ in model.measureExitIfNeeded() }
        .confirmationDialog("Normal internete geçilsin mi?", isPresented: $confirmDirect, titleVisibility: .visible) {
            Button("Normal interneti aç", role: .destructive) { model.changeMode("direct") }
            Button("Vazgeç", role: .cancel) {}
        } message: {
            Text("VPN kapanır; Asus2.0 ağındaki tüm cihazlar gerçek IP adresiyle internete çıkar.")
        }
        .sheet(isPresented: $showHelpersSheet) { helperUpdateSheet }
    }

    // MARK: Çerçeve

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "wifi.router.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Theme.accent.gradient, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 2) {
                    Text("HappRouter").font(AppFont.bold(15))
                    Text("Mi Router 4C · Sürüm 1.5")
                        .font(AppFont.regular(11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 20)

            VStack(spacing: 4) {
                ForEach(AppPage.allCases) { item in
                    sidebarButton(item)
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 16)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 4) {
                    appearanceButton("system", title: "Sistem", symbol: "display")
                    appearanceButton("light", title: "Açık", symbol: "sun.max")
                    appearanceButton("dark", title: "Koyu", symbol: "moon.stars")
                }
                .padding(4)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.stroke))
                HStack(spacing: 8) {
                    Circle().fill(heroTint).frame(width: 8, height: 8)
                    Text(heroTitle).font(AppFont.medium(12)).lineLimit(1)
                    Spacer()
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 250)
    }

    /// Kenar çubuğunda sayfayı açmadan görülen küçük sayaç.
    private func sidebarCount(_ item: AppPage) -> String? {
        guard let status = model.status else { return nil }
        switch item {
        case .vpn: return nodes.isEmpty ? nil : "\(aliveNodes.count)/\(nodes.count)"
        case .devices: return "\(status.devices.count)"
        default: return nil
        }
    }

    private func sidebarButton(_ item: AppPage) -> some View {
        let selected = page == item
        return Button { selectedPage = item } label: {
            HStack(spacing: 11) {
                Image(systemName: item.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(selected ? Theme.accent : Color.primary.opacity(0.8))
                    .frame(width: 28, height: 28)
                    .background(selected ? Theme.accent.opacity(0.12) : Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 8))
                Text(item.title)
                    .font(selected ? AppFont.semiBold(13) : AppFont.medium(13))
                    .foregroundStyle(selected ? Theme.accent : Color.primary)
                Spacer(minLength: 0)
                if let count = sidebarCount(item) {
                    Text(count).font(AppFont.semiBold(11)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.accent.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func appearanceButton(_ value: String, title: String, symbol: String) -> some View {
        let selected = appearance == value
        return Button { appearance = value } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                Text(title).font(AppFont.semiBold(10))
            }
            .foregroundStyle(selected ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(selected ? Theme.accent : Color.clear,
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) görünüm")
    }

    private var pageHeader: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(page.title).font(AppFont.display(28))
                Text(page.subtitle).font(AppFont.regular(13)).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.refresh()
            } label: {
                Label("Yenile", systemImage: "arrow.clockwise")
            }
            .disabled(model.busy)
        }
    }

    /// Tüm sayfalarda sabit duran durum çubuğu: son mesaj, meşgul göstergesi, güncelleme zamanı.
    private var statusBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if model.busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: model.tone.symbol).foregroundStyle(model.tone.color)
                }
                Text(model.message)
                    .font(AppFont.medium(12))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 12)
                if let last = model.lastRefresh {
                    Text("Güncellendi: ").font(AppFont.regular(11)).foregroundStyle(.secondary)
                    + Text(last, style: .relative).font(AppFont.regular(11)).foregroundStyle(.secondary)
                    + Text(" önce").font(AppFont.regular(11)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func sectionTitle(_ text: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(AppFont.bold(16))
            Spacer()
            if let detail {
                Text(detail).font(AppFont.medium(12)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    /// Tıklanınca ilgili sayfayı açan özet kutusu.
    private func tile(_ title: String, _ value: String, _ caption: String, symbol: String,
                      tint: Color = Theme.accent, to target: AppPage) -> some View {
        Button { selectedPage = target } label: {
            StatCard(title: title, value: value, caption: caption, symbol: symbol, tint: tint)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .padding(16)
                }
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .help("\(target.title) sayfasını aç")
    }

    /// Kartın içinde etiket, büyük değer ve açıklama.
    private func metric(_ label: String, _ value: String, _ caption: String,
                        tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(AppFont.medium(11)).foregroundStyle(.secondary)
            Text(value)
                .font(AppFont.bold(18)).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.7)
                .textSelection(.enabled)
            Text(caption)
                .font(AppFont.regular(11)).foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Durum özeti

    private var heroTint: Color {
        if model.reachable == false { return .red }
        if model.status == nil { return .orange }
        if isDirect { return .blue }
        if model.exitError != nil { return .orange }
        return vpnRunning ? Theme.accent : .orange
    }

    private var heroSymbol: String {
        if model.reachable == false { return "wifi.exclamationmark" }
        if model.status == nil { return "hourglass" }
        if isDirect { return "network" }
        return vpnRunning ? "checkmark.shield.fill" : "hourglass"
    }

    private var heroTitle: String {
        if model.reachable == false { return "Router'a ulaşılamıyor" }
        if model.status == nil { return "Kontrol ediliyor…" }
        if isDirect { return "Normal internet açık" }
        if model.exitError != nil { return "VPN çıkışı doğrulanamadı" }
        return vpnRunning ? "VPN çalışıyor" : "VPN başlatılıyor"
    }

    private var heroDetail: String {
        if model.reachable == false {
            return "Mac'in router'ın LAN portuna ya da Asus2.0 Wi-Fi ağına bağlı olduğundan emin ol. Bağlantı gelince bu ekran kendiliğinden güncellenir."
        }
        if model.status == nil { return "Router'dan durum bilgisi bekleniyor." }
        if isDirect { return "Asus2.0 ağındaki cihazlar VPN kullanmadan, gerçek IP adresiyle internete çıkıyor." }
        if model.exitError != nil { return "Router VPN servisi açık, fakat internet çıkışı son testte doğrulanamadı." }
        guard vpnRunning else { return "VPN servisi hazır olunca durum otomatik güncellenir." }
        if isAutoGroup { return "Asus2.0 cihazları otomatik sunucu grubunun en hızlısı üzerinden internete çıkıyor." }
        if let name = activeNode?.name { return "Asus2.0 cihazları \(name) sunucusu üzerinden internete çıkıyor." }
        return "Asus2.0 cihazları VPN üzerinden internete çıkıyor."
    }

    private var heroCard: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(systemName: heroSymbol)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(heroTint)
                .frame(width: 64, height: 64)
                .background(heroTint.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(heroTitle).font(AppFont.display(22))
                Text(heroDetail)
                    .font(AppFont.regular(13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            if model.reachable == true && isDirect {
                Button { model.changeMode("vpn") } label: {
                    Label("VPN'i aç", systemImage: "checkmark.shield")
                }
                .buttonStyle(AppActionButtonStyle(prominent: true))
                .disabled(model.busy)
            } else if model.reachable == true && vpnRunning {
                Button { model.test() } label: {
                    Label(model.exitChecking ? "Ölçülüyor…" : "IP'yi yenile", systemImage: "arrow.clockwise")
                }
                .buttonStyle(AppActionButtonStyle(prominent: true))
                .disabled(model.exitChecking)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [heroTint.opacity(0.14), heroTint.opacity(0.04)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(heroTint.opacity(0.25)))
    }

    // MARK: Genel Bakış

    private var overviewPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            heroCard
            LazyVGrid(columns: grid3, spacing: 12) {
                tile("Aktif sunucu", activeServerName, activeServerCaption,
                     symbol: "server.rack", to: .vpn)
                tile("VPN çıkış IP", vpnExitText, vpnExitDetail,
                     symbol: "globe", tint: model.exitError == nil ? Theme.accent : .orange, to: .vpn)
                tile("Çalışan sunucu",
                     nodes.isEmpty ? "—" : "\(aliveNodes.count) / \(nodes.count)",
                     aliveNodes.first?.delay.map { "En hızlısı \(Int($0)) ms" } ?? "Abonelik ekle",
                     symbol: "checklist", tint: aliveNodes.isEmpty ? .orange : Theme.accent, to: .vpn)
                tile("Bağlı cihaz", model.status.map { "\($0.devices.count)" } ?? "—",
                     "Bugün indirilen: \(bytes(model.status?.wifiDownloadToday))",
                     symbol: "laptopcomputer.and.iphone", to: .devices)
                tile("Router", "CPU \(cpuText) · RAM \(ramText)",
                     model.status == nil ? "" : "Açık kalma: \(uptimeText)",
                     symbol: "wifi.router", tint: (ramPercent ?? 0) >= 90 || (model.status?.cpuPercent ?? 0) >= 85 ? .orange : Theme.accent, to: .router)
                tile("Abonelik", daysRemaining.map { $0 == 0 ? "Süre doldu" : "\($0) gün" } ?? "—",
                     daysRemaining == nil ? "Bitiş tarihi ayarlanmadı" : "kaldı",
                     symbol: "calendar", tint: subscriptionTint, to: .vpn)
            }
            issuesCard
        }
    }

    private typealias Issue = (state: HealthState, title: String, detail: String)

    /// Yalnızca dikkat isteyen durumlar; her şey yolundaysa liste boş kalır.
    private var issues: [Issue] {
        if model.reachable == false {
            return [(.bad, "Router erişimi", "Mac'i Asus2.0 ağına veya router'ın LAN portuna bağla")]
        }
        guard let status = model.status else { return [] }
        var list: [Issue] = []
        if status.wanUp == false {
            list.append((.bad, "İnternet (WAN)", "Router'ın WAN portu IP almadı"))
        }
        if !isDirect {
            if !status.vpnRunning { list.append((.warn, "VPN servisi", "Çalışmıyor veya başlatılıyor")) }
            if let error = model.exitError { list.append((.warn, "VPN çıkış IP", error)) }
            if status.selectionMode == "unavailable" {
                list.append((.warn, "Router yardımcıları", "Sunucu seçimi için Router sayfasından güncelle"))
            }
            if nodes.isEmpty {
                list.append((.warn, "Sunucular", "Abonelik eklenmemiş"))
            } else if aliveNodes.isEmpty {
                list.append((.bad, "Sunucular", "Çalışan sunucu yok · En iyiyi seç ile tara"))
            } else if aliveNodes.count <= 2 {
                list.append((.warn, "Sunucular", "Yalnızca \(aliveNodes.count) sunucu çalışıyor"))
            }
        }
        if let days = daysRemaining, days <= 3 {
            list.append((days == 0 ? .bad : .warn, "Abonelik", days == 0 ? "Süre doldu" : "\(days) gün kaldı"))
        }
        if let ram = ramPercent, ram >= 90 {
            list.append((.warn, "Router belleği", "RAM %\(ram) dolu"))
        }
        return list
    }

    private var issuesCard: some View {
        let list = issues
        return Card("Dikkat edilmesi gerekenler", symbol: "stethoscope", accessory: {
            if model.status != nil || model.reachable == false {
                Badge(text: list.isEmpty ? "Sorun yok" : "\(list.count) uyarı",
                      color: list.isEmpty ? Theme.accent : .orange)
            }
        }) {
            if list.isEmpty {
                Label(model.status == nil ? "Router'dan bilgi bekleniyor…" : "Her şey yolunda. Sorun çıkarsa burada görünür.",
                      systemImage: model.status == nil ? "hourglass" : "checkmark.circle.fill")
                    .font(AppFont.medium(13))
                    .foregroundStyle(model.status == nil ? Color.secondary : Theme.accent)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(list.enumerated()), id: \.offset) { index, issue in
                        if index > 0 { Divider() }
                        HealthRow(state: issue.state, title: issue.title, detail: issue.detail)
                    }
                }
            }
        }
    }

    private var subscriptionTint: Color {
        guard let days = daysRemaining else { return .secondary }
        return days <= 3 ? .orange : Theme.accent
    }

    // MARK: VPN Ayarları

    private var vpnPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                HStack(alignment: .center, spacing: 18) {
                    metric("Aktif sunucu", activeServerName, activeServerCaption)
                    Divider().frame(height: 52)
                    metric("İnternette görünen VPN IPv4", vpnExitText, vpnExitDetail,
                           tint: model.exitIP == nil ? .secondary : .primary)
                    Button { model.test() } label: {
                        Label(model.exitIP == nil ? "IP'yi ölç" : "IP'yi yenile", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.exitChecking || !vpnRunning || isDirect)
                }
            }
            serversCard
            sectionTitle("Abonelik ayarları")
            subscriptionCard
            serverChangeCard
            backupSubscriptionCard
        }
    }

    private var hasProfile: Bool {
        !model.subscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Sunucu yoksa kurulum açık gelir; varsa kapalı durur, gerekince açılır.
    private var setupExpanded: Bool { showSetup || nodes.isEmpty }

    private var serverChangeCard: some View {
        Card("Ana abonelik ve HWID", subtitle: "Sunucu listesini yeniden kurar ve VPN'i açar.",
             symbol: "arrow.triangle.2.circlepath",
             accessory: {
                 if !nodes.isEmpty {
                     Button { showSetup.toggle() } label: {
                         Label(setupExpanded ? "Gizle" : "Aç",
                               systemImage: setupExpanded ? "chevron.up" : "chevron.down")
                     }
                 }
             }) {
            if setupExpanded { setupContent }
        }
    }

    private var setupContent: some View {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("HWID").font(AppFont.medium(12)).foregroundStyle(.secondary)
                        TextField(DeviceHWID.value, text: $hwidOverride)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                            .frame(maxWidth: 260)
                    }
                    Text(hwidOverride.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "Boş: bu Mac'in kendi ID'si (\(DeviceHWID.value)) gönderilir."
                         : "Abonelik bu HWID ile istenir; sağlayıcıya verdiğiniz ID ile aynı olmalı.")
                        .font(AppFont.regular(11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    StepHeader(number: 1, title: "Bağlantıyı ekle",
                               done: !model.previewNodes.isEmpty, active: true)
                    Text("1. abonelik veya sunucu profili")
                        .font(AppFont.medium(12)).foregroundStyle(.secondary)
                    HStack(alignment: .top) {
                        Group {
                            if model.showSubscription {
                                TextEditor(text: $model.subscription)
                                    .font(AppFont.regular(12))
                                    .scrollContentBackground(.hidden)
                                    .padding(6)
                                    .frame(height: 92)
                                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
                            } else {
                                SecureField("Hysteria2 veya HTTPS abonelik bağlantısı", text: $model.subscription)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .disabled(model.busy)
                        .onChange(of: model.subscription) { _, _ in
                            model.previewNodes = []
                            model.selectedNodeTag = ""
                            model.candidateExitIP = nil
                            model.candidateError = nil
                            model.profileError = nil
                        }
                        Button { model.pasteProfile() } label: {
                            Label("Yapıştır", systemImage: "doc.on.clipboard")
                        }
                        .disabled(model.busy)
                        Button { model.showSubscription.toggle() } label: {
                            Image(systemName: model.showSubscription ? "eye.slash" : "eye")
                        }
                        .help(model.showSubscription ? "Profili gizle" : "Profili göster")
                    }
                    Text("2. abonelik · isteğe bağlı")
                        .font(AppFont.medium(12)).foregroundStyle(.secondary)
                    HStack(alignment: .top) {
                        Group {
                            if model.showSubscription {
                                TextEditor(text: $model.additionalSubscription)
                                    .font(AppFont.regular(12))
                                    .scrollContentBackground(.hidden)
                                    .padding(6)
                                    .frame(height: 58)
                                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
                            } else {
                                SecureField("İkinci HTTPS abonelik adresi", text: $model.additionalSubscription)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .disabled(model.busy)
                        .onChange(of: model.additionalSubscription) { _, _ in
                            model.previewNodes = []
                            model.selectedNodeTag = ""
                            model.candidateExitIP = nil
                            model.candidateError = nil
                            model.profileError = nil
                        }
                        Button { model.pasteProfile(additional: true) } label: {
                            Label("Yapıştır", systemImage: "doc.on.clipboard")
                        }
                        .disabled(model.busy)
                        if !model.additionalSubscription.isEmpty {
                            Button { model.additionalSubscription = "" } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .help("İkinci aboneliği kaldır")
                            .disabled(model.busy)
                        }
                    }
                    HStack {
                        Button { model.preview() } label: {
                            Label("Sunucuları getir", systemImage: "arrow.down.to.line")
                        }
                        .disabled(model.busy || !hasProfile)
                        Button { model.apply() } label: {
                            Label("Router'a kur", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(AppActionButtonStyle(prominent: true))
                        .disabled(model.busy || !hasProfile || model.reachable != true)
                        Button {
                            if isDirect || !vpnRunning { model.changeMode("vpn") } else { model.test() }
                        } label: {
                            Label(isDirect || !vpnRunning ? "VPN'i çalıştır" : "VPN'i test et", systemImage: "play.fill")
                        }
                        .disabled(model.busy || model.exitChecking || model.reachable != true)
                        Spacer()
                    }
                    Text("Ana kurulum başarılıysa mevcut listeyi yeniler. Yedek eklemek için aşağıdaki alanı kullan. VPN'i çalıştır, router'da kayıtlı profili kullanır.")
                        .font(AppFont.regular(11)).foregroundStyle(.secondary)
                    if let error = model.profileError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(AppFont.medium(12)).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    DisclosureGroup(isExpanded: $showServerHelp) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Hysteria2 içeren HTTPS abonelik bağlantısını veya hy2:// profilini yapıştır.")
                            Text("Happ'teki hysteria2:// bağlantısını da ayrı satırda kullanabilirsin. Kurulum VPN çıkışını router üzerinden doğrular.")
                                .foregroundStyle(.secondary)
                            Text("Birden fazla hysteria2:// adresi için göz simgesini açıp her adresi ayrı satıra yapıştır.")
                                .foregroundStyle(.secondary)
                            Text("İki HTTPS aboneliği için adresleri 1. ve 2. alanlara ayrı ayrı yapıştır.")
                                .foregroundStyle(.secondary)
                        }
                        .font(AppFont.regular(12))
                        .padding(.top, 6)
                    } label: {
                        Text("Profil nasıl alınır?").font(AppFont.medium(12)).foregroundStyle(Theme.accent)
                    }
                }
                if !model.previewNodes.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            StepHeader(number: 2, title: "En uygun sunucuyu test et",
                                       done: model.candidateExitIP != nil, active: true)
                            Spacer()
                            Badge(text: "\(model.previewNodes.count) sunucu", color: Theme.accent)
                        }
                        if model.previewNodes.count > 1 {
                            VStack(spacing: 0) {
                                ForEach(model.previewNodes) { node in
                                    HStack(spacing: 10) {
                                        Image(systemName: model.selectedNodeTag == node.tag ? "checkmark.circle.fill" : "server.rack")
                                            .foregroundStyle(model.selectedNodeTag == node.tag ? Theme.accent : .secondary)
                                        Text(node.name).font(AppFont.medium(12)).lineLimit(1)
                                        Spacer()
                                        if model.selectedNodeTag == node.tag {
                                            Text("Önerilen").font(AppFont.medium(11)).foregroundStyle(Theme.accent)
                                        }
                                    }
                                    .padding(.vertical, 7).padding(.horizontal, 10)
                                    if node.id != model.previewNodes.last?.id { Divider() }
                                }
                            }
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        } else if let only = model.previewNodes.first {
                            Label(only.name, systemImage: "server.rack").font(AppFont.medium(13))
                        }
                        if let ip = model.candidateExitIP {
                            Label("Bağlantı başarılı · Çıkış IP: \(ip)", systemImage: "checkmark.circle.fill")
                                .font(AppFont.medium(12)).foregroundStyle(Theme.accent)
                        } else if let error = model.candidateError {
                            Label(error, systemImage: "xmark.circle.fill")
                                .font(AppFont.regular(12)).foregroundStyle(.red)
                        } else {
                            Text("Test sırasında VPN kısa süre yeniden bağlanır; kayıtlı profil korunur.")
                                .font(AppFont.regular(12)).foregroundStyle(.secondary)
                        }
                        Button { model.probeProfile() } label: {
                            Label(model.candidateExitIP == nil ? "En uygun sunucuyu bul" : "Tekrar ölç",
                                  systemImage: "play.fill")
                        }
                        .buttonStyle(AppActionButtonStyle(prominent: model.candidateExitIP == nil))
                        .disabled(model.busy)
                    }
                }
            }
    }

    private var backupSubscriptionCard: some View {
        Card("Yedek abonelik ekle",
             subtitle: "Çalışan bütün sunucuları mevcut listeye ekler; sonda VPN bir kez yeniden başlar.",
             symbol: "plus.square.on.square") {
            HStack {
                SecureField("HTTPS veya happ://crypt5 abonelik adresi", text: $model.backupSubscription)
                    .textFieldStyle(.roundedBorder)
                    .disabled(model.busy)
                Button { model.backupSubscription = NSPasteboard.general.string(forType: .string) ?? "" } label: {
                    Label("Yapıştır", systemImage: "doc.on.clipboard")
                }
                .disabled(model.busy)
                Button { model.appendBackup() } label: {
                    Label("Yedekleri ekle", systemImage: "plus")
                }
                .buttonStyle(AppActionButtonStyle(prominent: true))
                .disabled(model.busy || model.reachable != true ||
                          model.backupSubscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("Yeni abonelikte VPN çıkışı çalışan profiller doğrulanır. Başarısız profiller otomatik geçişe eklenmez.")
                .font(AppFont.regular(11)).foregroundStyle(.secondary)
        }
    }

    private var serversSubtitle: String {
        if isDirect { return "Normal internet açık; sunucular kullanılmıyor." }
        if nodes.isEmpty { return "Abonelik ekleyince sunucular burada listelenir." }
        return "\(aliveNodes.count) / \(nodes.count) çalışıyor · \(selectionText.lowercased()) · en hızlısı üstte"
    }

    private var serversAccessory: some View {
        HStack(spacing: 8) {
            if !isDirect && model.status != nil {
                Button { model.restartVPN() } label: {
                    Label("VPN'i yeniden başlat", systemImage: "arrow.clockwise")
                }
                .buttonStyle(AppActionButtonStyle(prominent: false))
                .disabled(model.busy || model.reachable != true)
                .help("Router'daki VPN'i aynı sunucu ayarıyla yeniden başlatır. Bağlantı 1-2 dakika kesilir.")
            }
            serverSelectionAccessory
        }
    }

    @ViewBuilder private var serverSelectionAccessory: some View {
        if model.status?.selectionMode == "unavailable" {
            Badge(text: "Yardımcılar gerekli", color: .orange)
        } else if slowProbe || model.status?.selectionMode == "manual" {
            Button { model.selectNode() } label: {
                Label(slowProbe ? "En iyiyi seç" : "Otomatiğe dön", systemImage: "bolt.fill")
            }
            .buttonStyle(AppActionButtonStyle(prominent: true))
            .disabled(model.busy || model.reachable != true)
            .help("Tüm sunucuları dener ve en hızlı çalışana geçer. Tarama birkaç dakika sürer.")
        } else if model.status != nil {
            Badge(text: "Otomatik", color: Theme.accent)
        }
    }

    private var serversCard: some View {
        // sing-box: yalnızca gerçek çıkış testini geçenler, en hızlısı üstte; hiçbiri geçmezse liste boş kalmasın.
        let list = slowProbe && !aliveNodes.isEmpty ? aliveNodes : nodes
        let hidden = nodes.count - list.count
        return Card("Sunucular", subtitle: serversSubtitle, symbol: "server.rack",
                    accessory: { serversAccessory }) {
            if list.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.title2).foregroundStyle(.secondary)
                    Text("Henüz sunucu listesi yok").font(AppFont.semiBold(13))
                    Text("Aşağıdan VPN aboneliği ekle.")
                        .font(AppFont.regular(12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14)
            } else {
                VStack(spacing: 2) {
                    HStack {
                        Text("SUNUCU")
                        Spacer()
                        Text("GECİKME").frame(width: 80, alignment: .trailing)
                        Text("").frame(width: 64)
                    }
                    .font(AppFont.semiBold(10)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.bottom, 4)
                    ForEach(list) { node in
                        nodeRow(node, fastest: node.alive == true && node.tag == list.first?.tag && node.delay != nil)
                    }
                }
            }
            if slowProbe && hidden > 0 {
                Label("\(hidden) sunucu son 30 dakikada yanıt vermedi, listede gösterilmiyor.",
                      systemImage: "eye.slash")
                    .font(AppFont.regular(11)).foregroundStyle(.secondary)
            }
            if let error = model.serverActionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.medium(12)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup {
                Text(slowProbe
                     ? "ms, router'ın her 5 dakikada bu sunucu üzerinden yaptığı deneme isteğinin süresidir; ölçüm aktif sunucuyu ve çıkış IP'sini değiştirmez. Yeşil: hızlı, turuncu: orta, kırmızı: yavaş. En iyiyi seç tüm sunucuları yeniden dener. Hepsi kesilirse VPN koruması doğrudan internete geçişi engeller."
                     : "ms, router üzerinden yapılan son VPN çıkış testinin süresidir; canlı hız ölçümü değildir. Etkin sunucu düzenli ölçülür. Hepsi kesilirse VPN koruması doğrudan internete geçişi engeller.")
                    .font(AppFont.regular(12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            } label: {
                Text("Ölçüm bilgisi").font(AppFont.medium(12)).foregroundStyle(Theme.accent)
            }
        }
    }

    private func nodeRow(_ node: Node, fastest: Bool) -> some View {
        let alive = node.alive == true
        let isActive = model.status?.activeOutbound == node.tag
            || (model.status?.activeOutbound == "auto" && model.status?.autoGroup?.contains(node.tag) == true)
        let configured = node.configured == true || (node.configured == nil && isActive)
        let isBest = slowProbe ? fastest : (model.status?.best == node.tag && alive)
        return HStack(spacing: 10) {
            Circle().fill(alive ? node.delay.map(latencyTint) ?? Theme.accent : Color.secondary.opacity(0.4))
                .frame(width: 9, height: 9)
            Text(node.name).font(isActive ? AppFont.semiBold(13) : AppFont.medium(13)).lineLimit(1)
            if isActive { Badge(text: "Aktif", color: Theme.accent) }
            if isBest && !isActive { Badge(text: "En hızlı", color: .green) }
            Spacer()
            Group {
                if !alive {
                    Text("Yanıt yok").font(AppFont.regular(12)).foregroundStyle(.secondary)
                } else if let delay = node.delay {
                    Text("\(Int(delay)) ms").font(AppFont.semiBold(13)).foregroundStyle(latencyTint(delay))
                        .help("Son başarılı VPN çıkış testinin süresi")
                } else {
                    Text("Ölçülmedi").font(AppFont.medium(11)).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .frame(width: 80, alignment: .trailing)
            Group {
                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel("Etkin")
                } else if configured {
                    Button("Seç") { model.selectNode(node.tag) }
                        .disabled(model.busy || model.reachable != true ||
                                  model.status?.selectionMode == "unavailable")
                } else {
                    Text("Profil gerekli").font(AppFont.medium(10)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 34)
        }
        .padding(.vertical, 5).padding(.horizontal, 10)
        .background(isActive ? Theme.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var subscriptionCard: some View {
        Card("Abonelik bitiş tarihi",
             subtitle: "Süre dolunca router normal internete geçer.",
             symbol: "calendar",
             accessory: {
                 if let days = daysRemaining {
                     Badge(text: days == 0 ? "Süre doldu" : "\(days) gün kaldı", color: subscriptionTint)
                 }
             }) {
            HStack(spacing: 12) {
                DatePicker("Bitiş günü", selection: $model.expiration, displayedComponents: .date)
                    .datePickerStyle(.compact)
                Button { model.saveExpiry() } label: {
                    Label("Router'a kaydet", systemImage: "square.and.arrow.down")
                }
                .disabled(model.busy)
                Spacer()
            }
            if let days = daysRemaining, days <= 3 {
                Label("Yeni profil yükleyip bitiş tarihini güncelle.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.medium(12)).foregroundStyle(.orange)
            }
        }
    }

    // MARK: Tanı

    private var diagnosticsPage: some View {
        let reachable = model.reachable == true
        return VStack(alignment: .leading, spacing: 18) {
            Card("Bağlantı denetimi", subtitle: "Yukarıdan aşağı kontrol et; ilk kırmızı satır sorunun yeridir.",
                 symbol: "stethoscope") {
                VStack(alignment: .leading, spacing: 12) {
                    HealthRow(state: reachable ? .good : (model.reachable == false ? .bad : .unknown),
                              title: "1. Router erişimi",
                              detail: reachable ? "192.168.1.1 erişilebilir" : "Asus2.0 Wi-Fi veya LAN bağlantısını kontrol et")
                    Divider()
                    HealthRow(state: !reachable ? .unknown : (model.status?.wanUp == true ? .good : .bad),
                              title: "2. WAN adresi",
                              detail: reachable ? (model.status?.wanIPv4 ?? "Ofis ağından IP alınmadı") : "Router'a bağlanınca ölçülecek")
                    Divider()
                    HealthRow(state: !reachable ? .unknown : (vpnRunning ? .good : .warn),
                              title: "3. VPN servisi",
                              detail: reachable ? (vpnRunning ? "Dinleyiciler hazır" : "Başlatılıyor veya hata var") : "Bilinmiyor")
                    Divider()
                    HealthRow(state: !reachable || nodes.isEmpty ? .unknown : (aliveNodes.isEmpty ? .bad : .good),
                              title: "4. Sunucular",
                              detail: reachable && !nodes.isEmpty ? "\(aliveNodes.count) / \(nodes.count) çalışıyor" : "Bilinmiyor")
                    Divider()
                    HealthRow(state: model.exitIP != nil && reachable ? .good :
                                  (model.exitError != nil && reachable ? .warn : .unknown),
                              title: "5. VPN çıkışı",
                              detail: reachable ? (model.exitIP ?? model.exitError ?? "Test bekleniyor") : "Bilinmiyor")
                }
            }
            Card("Paylaşılabilir tanı raporu",
                 subtitle: "WAN, VPN ve yeniden başlatmadan sonra kalan olaylar. Abonelik parolaları rapora eklenmez.",
                 symbol: "doc.text.magnifyingglass") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Button { model.loadLogs() } label: {
                            Label("Tanıyı yenile", systemImage: "arrow.clockwise")
                        }
                        .disabled(model.logBusy)
                        Button { copyDiagnostics() } label: {
                            Label("Raporu kopyala", systemImage: "doc.on.doc")
                        }
                        .disabled(model.logs.isEmpty || model.logBusy)
                        Button { saveDiagnostics() } label: {
                            Label("Raporu kaydet", systemImage: "square.and.arrow.down")
                        }
                        .disabled(model.logs.isEmpty || model.logBusy)
                        if model.logBusy { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    ScrollViewReader { reader in
                        ScrollView([.horizontal, .vertical]) {
                            Text(model.logs.isEmpty ? "Tanı raporu hazırlanıyor…" : model.logs)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .id("report-top")
                        }
                        .onChange(of: model.logs) { _, _ in
                            reader.scrollTo("report-top", anchor: .topLeading)
                        }
                    }
                    .frame(height: 320)
                    .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            backupsCard
            Card("Başka ofiste bağlantı", symbol: "cable.connector") {
                Text("Ofis internet kablosunu router'ın WAN portuna tak. Mac'i Asus2.0 Wi-Fi ağına veya router'ın LAN portuna bağla. WAN DHCP ile IP alırsa VPN otomatik başlar; sorun olursa üstteki raporu kaydedip paylaş.")
                    .font(AppFont.regular(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { model.loadLogs() }
    }

    private var backupsCard: some View {
        Card("Günlük tanı yedekleri", subtitle: "Router her gün kaydeder · son 30 gün", symbol: "archivebox") {
            HStack(spacing: 10) {
                Picker("Gün", selection: $model.selectedBackupDate) {
                    if model.backups.isEmpty {
                        Text("Yedek yok").tag("")
                    } else {
                        ForEach(model.backups) { entry in
                            Text(entry.date).tag(entry.date)
                        }
                    }
                }
                .frame(width: 190)
                .disabled(model.backups.isEmpty || model.backupBusy)
                Button("Göster") { model.openBackup() }
                    .disabled(model.selectedBackupDate.isEmpty || model.backupBusy)
                Button("Günlüğü kaydet") { model.openBackup(export: true) }
                    .disabled(model.selectedBackupDate.isEmpty || model.backupBusy)
                Spacer(minLength: 8)
                if model.backupBusy { ProgressView().controlSize(.small) }
                Button("Şimdi yedekle") { model.createBackup() }
                    .disabled(model.backupBusy)
            }
            if !model.backupLog.isEmpty {
                Text(model.backupLogDate)
                    .font(AppFont.semiBold(12)).foregroundStyle(.secondary)
                ScrollView([.horizontal, .vertical]) {
                    Text(model.backupLog)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 200)
                .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("Alan azalınca en eski yedekler otomatik silinir.")
                .font(AppFont.regular(11)).foregroundStyle(.secondary)
        }
        .onAppear { model.loadBackups() }
    }

    private func copyDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(model.logs, forType: .string)
        model.notify("Tanı raporu panoya kopyalandı", .success)
    }

    private func saveDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "HappRouter-tani.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.logs.write(to: url, atomically: true, encoding: .utf8)
            model.notify("Tanı raporu kaydedildi", .success)
        } catch {
            model.notify("Rapor kaydedilemedi: \(error.localizedDescription)", .error)
        }
    }

    // MARK: Router

    private var routerPage: some View {
        let status = model.status
        return VStack(alignment: .leading, spacing: 18) {
            sectionTitle("İnternet modu")
            HStack(alignment: .top, spacing: 12) {
                ModeCard(title: "VPN modu",
                         symbol: "checkmark.shield.fill", tint: Theme.accent,
                         selected: !isDirect && status != nil,
                         disabled: model.busy || status == nil || !vpnRunning) {
                    model.changeMode("vpn")
                }
                ModeCard(title: "Normal internet",
                         symbol: "network", tint: .blue,
                         selected: isDirect,
                         disabled: model.busy || status == nil) {
                    confirmDirect = true
                }
            }
            if !isDirect && status != nil && !vpnRunning {
                Label("VPN servisi çalışmıyor, bu yüzden VPN moduna şu an geçilemez.",
                      systemImage: "info.circle")
                    .font(AppFont.regular(12)).foregroundStyle(.secondary)
            }

            sectionTitle("Sağlık")
            LazyVGrid(columns: grid4, spacing: 12) {
                StatCard(title: "İşlemci", value: cpuText, caption: "Anlık kullanım", symbol: "cpu",
                         tint: (status?.cpuPercent ?? 0) >= 85 ? .orange : Theme.accent)
                StatCard(title: "Bellek", value: ramText, caption: ramDetail, symbol: "memorychip",
                         tint: (ramPercent ?? 0) >= 90 ? .orange : Theme.accent)
                StatCard(title: "Açık kalma", value: status == nil ? "—" : uptimeText,
                         caption: "Son yeniden başlatmadan beri", symbol: "clock")
                StatCard(title: "İnternet (WAN)", value: status?.wanIPv4 ?? "—",
                         caption: status == nil ? "" : (status?.wanUp == false ? "Bağlı değil" : "Bağlı"),
                         symbol: "network", tint: status?.wanUp == false ? .red : Theme.accent)
            }

            sectionTitle("Trafik", detail: "Router açıldığından beri · yeniden başlayınca sıfırlanır")
            LazyVGrid(columns: grid3, spacing: 12) {
                StatCard(title: "Wi-Fi", value: bytes((status?.wifi.rx ?? 0) + (status?.wifi.tx ?? 0)),
                         caption: status == nil ? "" : "↓ \(bytes(status?.wifi.tx)) · ↑ \(bytes(status?.wifi.rx))",
                         symbol: "wifi")
                StatCard(title: "İnternet (WAN)", value: bytes((status?.wan.rx ?? 0) + (status?.wan.tx ?? 0)),
                         caption: status == nil ? "" : "↓ \(bytes(status?.wan.rx)) · ↑ \(bytes(status?.wan.tx))",
                         symbol: "network")
                StatCard(title: "VPN tüneli",
                         value: status?.vpnBytes.map { bytes(($0.rx ?? 0) + ($0.tx ?? 0)) } ?? "—",
                         caption: status?.vpnBytes == nil ? "Bu arka uçta ölçülmüyor" : "",
                         symbol: "shield.lefthalf.filled")
            }

            sectionTitle("Bakım")
            HStack(spacing: 12) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Router yardımcıları").font(AppFont.bold(15))
                    Text("Betikleri ve zamanlayıcıları günceller; VPN profilini değiştirmez.")
                        .font(AppFont.regular(11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.helperUpdate = .idle
                    showHelpersSheet = true
                } label: {
                    Label("Yardımcıları güncelle", systemImage: "arrow.down.circle")
                }
                .disabled(model.busy)
                .help("Mevcut OpenWrt üzerindeki HappRouter betiklerini ve zamanlayıcıları günceller. Paket veya firmware yüklemez; VPN sunucu profilini değiştirmez.")
            }
            .padding(16)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
        }
    }

    private var helperUpdateSheet: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 48, height: 48)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Router yardımcıları").font(AppFont.display(22))
                    Text("Mi Router 4C · 192.168.1.1")
                        .font(AppFont.regular(12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button { showHelpersSheet = false } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(model.busy)
                .accessibilityLabel("Kapat")
            }

            VStack(spacing: 0) {
                helperUpdateRow("Router kontrolü", detail: "Model ve OpenWrt bileşenleri", symbol: "checkmark.shield")
                Divider().padding(.leading, 44)
                helperUpdateRow("Yardımcı dosyalar", detail: "VPN, süre ve trafik betikleri", symbol: "square.stack.3d.up")
                Divider().padding(.leading, 44)
                helperUpdateRow("Ölçüm görevleri", detail: "Sunucu ve cihaz verileri", symbol: "chart.bar.xaxis")
            }
            .padding(.horizontal, 16)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))

            helperUpdateFeedback

            HStack(spacing: 12) {
                Label("Mevcut VPN profili korunur", systemImage: "lock.shield")
                    .font(AppFont.medium(12)).foregroundStyle(.secondary)
                Spacer()
                switch model.helperUpdate {
                case .idle, .failure:
                    Button { model.install() } label: {
                        Label("Güncellemeyi başlat", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(AppActionButtonStyle(prominent: true))
                    .disabled(model.busy)
                case .running:
                    ProgressView().controlSize(.small)
                    Text("Güncelleniyor").font(AppFont.medium(12)).foregroundStyle(.secondary)
                case .success:
                    Button("Bitti") { showHelpersSheet = false }
                        .buttonStyle(AppActionButtonStyle(prominent: true))
                }
            }
        }
        .padding(24)
        .frame(width: 540)
        .font(AppFont.regular(14))
        .tint(Theme.accent)
        .interactiveDismissDisabled(model.busy)
    }

    private func helperUpdateRow(_ title: String, detail: String, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 32, height: 32)
                .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(AppFont.semiBold(13))
                Text(detail).font(AppFont.regular(11)).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 11)
    }

    @ViewBuilder private var helperUpdateFeedback: some View {
        switch model.helperUpdate {
        case .idle:
            EmptyView()
        case .running:
            Label("Dosyalar router'a aktarılıyor. İşlem bitene kadar bekle.", systemImage: "arrow.triangle.2.circlepath")
                .foregroundStyle(Theme.accent)
        case .success(let detail):
            Label(detail, systemImage: "checkmark.circle.fill")
                .foregroundStyle(Theme.accent)
        case .failure(let detail):
            Label(detail, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }

    // MARK: Cihazlar

    private var sortedDevices: [Device] {
        (model.status?.devices ?? []).sorted {
            ($0.downloadToday ?? 0) > ($1.downloadToday ?? 0)
        }
    }

    private var connectedWifiDownloadToday: Int64 {
        sortedDevices.filter { $0.type == "Wi-Fi" }
            .reduce(0) { $0 + ($1.downloadToday ?? 0) }
    }

    private var offlineBlockedMACs: [String] {
        let connected = Set(sortedDevices.map { $0.mac.lowercased() })
        return (model.status?.blockedMACs ?? []).filter { !connected.contains($0) }
    }

    private func deviceSymbol(_ device: Device) -> String {
        if device.type != "Wi-Fi" { return "cable.connector" }
        let name = (device.name ?? "").lowercased()
        if name.contains("iphone") || name.contains("android") || name.contains("galaxy")
            || name.contains("xiaomi") || name.contains("redmi") || name.contains("pixel")
            || name.hasSuffix("-a34") || name == "a34" { return "iphone" }
        if name.contains("ipad") || name.contains("tablet") { return "ipad" }
        if name.contains("mac") || name.contains("book") || name.contains("pc") || name.contains("laptop") {
            return "laptopcomputer"
        }
        return "wifi"
    }

    // Cihaz tablosunun sütun genişlikleri; başlık ve satırlar aynı değerleri kullanır.
    private let ipColumn: CGFloat = 120
    private let liveColumn: CGFloat = 90
    private let todayColumn: CGFloat = 100
    private let actionColumn: CGFloat = 150

    private var devicesPage: some View {
        let blockedCount = model.status?.blockedMACs.count ?? 0
        return VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: grid3, spacing: 12) {
                StatCard(title: "Bağlı cihaz", value: model.status.map { "\($0.devices.count)" } ?? "—",
                         caption: "Wi-Fi ve kablolu", symbol: "laptopcomputer.and.iphone")
                StatCard(title: "Bugün indirilen",
                         value: model.status == nil ? "—" : bytes(connectedWifiDownloadToday),
                         caption: "Bağlı Wi-Fi cihazları", symbol: "arrow.down.circle")
                StatCard(title: "İnterneti engelli", value: "\(blockedCount)",
                         caption: blockedCount == 0 ? "Engelli cihaz yok" : "Çevrimdışı olanlar dahil",
                         symbol: "hand.raised", tint: blockedCount == 0 ? Theme.accent : .red)
            }
            Card {
                if sortedDevices.isEmpty && offlineBlockedMACs.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "wifi.exclamationmark").font(.title2).foregroundStyle(.secondary)
                        Text("Cihaz görünmüyor").font(AppFont.semiBold(14))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 22)
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 14) {
                            Text("CİHAZ").frame(maxWidth: .infinity, alignment: .leading)
                            Text("YEREL IP").frame(width: ipColumn, alignment: .leading)
                            Text("ANLIK ↓").frame(width: liveColumn, alignment: .trailing)
                            Text("BUGÜN ↓").frame(width: todayColumn, alignment: .trailing)
                            Text("").frame(width: actionColumn)
                        }
                        .font(AppFont.semiBold(10)).foregroundStyle(.secondary)
                        .padding(.bottom, 8)
                        Divider()
                        ForEach(sortedDevices) { device in
                            deviceRow(device)
                            if device.id != sortedDevices.last?.id || !offlineBlockedMACs.isEmpty {
                                Divider()
                            }
                        }
                        ForEach(offlineBlockedMACs, id: \.self) { mac in
                            offlineBlockedRow(mac)
                            if mac != offlineBlockedMACs.last { Divider() }
                        }
                    }
                }
            }
        }
    }

    private func deviceRow(_ device: Device) -> some View {
        let isWifi = device.type == "Wi-Fi"
        let blocked = model.status?.blockedMACs.contains(device.mac.lowercased()) == true
        let live = model.deviceRates[device.mac]
        let maxToday = max(sortedDevices.compactMap(\.downloadToday).max() ?? 1, 1)
        let share = Double(device.downloadToday ?? 0) / Double(maxToday)
        var link = isWifi ? "Wi-Fi" : "Kablolu"
        if let mbps = device.wifiLinkMbps { link += " · \(Int(mbps.rounded())) Mbit/sn" }
        if let dbm = device.wifiSignalDbm { link += " · \(dbm) dBm" }
        return HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: deviceSymbol(device))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(blocked ? .red : Theme.accent)
                    .frame(width: 34, height: 34)
                    .background((blocked ? Color.red : Theme.accent).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(device.name?.isEmpty == false ? device.name! : "Bilinmeyen cihaz")
                            .font(AppFont.semiBold(13)).lineLimit(1)
                        if blocked { Badge(text: "Engelli", color: .red) }
                    }
                    Text(link).font(AppFont.regular(11)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(device.ip.flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                .font(AppFont.medium(12)).monospacedDigit()
                .textSelection(.enabled)
                .frame(width: ipColumn, alignment: .leading)
            Text(isWifi ? rate(live) : "—")
                .font(AppFont.medium(12)).monospacedDigit()
                .foregroundStyle((live ?? 0) > 50 * 1024 ? Theme.accent : .secondary)
                .frame(width: liveColumn, alignment: .trailing)
            VStack(alignment: .trailing, spacing: 5) {
                Text(device.downloadToday.map { bytes($0) } ?? "Veri yok")
                    .font(AppFont.semiBold(13)).monospacedDigit()
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(Theme.accent).frame(width: max(4, 90 * share))
                }
                .frame(width: 90, height: 5)
                .opacity(device.downloadToday == nil ? 0 : 1)
            }
            .frame(width: todayColumn, alignment: .trailing)
            Button {
                model.setDeviceBlocked(device.mac, blocked: !blocked)
            } label: {
                Label(blocked ? "Engeli kaldır" : "İnterneti engelle",
                      systemImage: blocked ? "lock.open" : "hand.raised")
            }
            .buttonStyle(AppActionButtonStyle(tint: blocked ? Theme.accent : .red,
                                              destructive: !blocked))
            .disabled(model.busy || model.reachable != true)
            .frame(width: actionColumn, alignment: .trailing)
        }
        .padding(.vertical, 10)
    }

    private func offlineBlockedRow(_ mac: String) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(width: 34, height: 34)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(mac).font(AppFont.semiBold(13)).monospacedDigit()
                    Text("Engelli · şu an bağlı değil").font(AppFont.regular(11)).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Engeli kaldır") { model.setDeviceBlocked(mac, blocked: false) }
                .buttonStyle(AppActionButtonStyle())
                .disabled(model.busy || model.reachable != true)
                .frame(width: actionColumn, alignment: .trailing)
        }
        .padding(.vertical, 10)
    }

    // MARK: Yardımcılar

    private var daysRemaining: Int? {
        guard let expires = model.status?.expiresAt, expires > 0 else { return nil }
        return max(0, Int(ceil(Date(timeIntervalSince1970: TimeInterval(expires)).timeIntervalSinceNow / 86400)))
    }

    private var uptimeText: String {
        let seconds = Int(model.status?.uptimeSeconds ?? 0)
        if seconds >= 86400 { return "\(seconds / 86400) gün \(seconds % 86400 / 3600) sa" }
        return seconds >= 3600 ? "\(seconds / 3600) sa \(seconds % 3600 / 60) dk" : "\(max(1, seconds / 60)) dk"
    }

    private var cpuText: String {
        guard let value = model.status?.cpuPercent else { return "—" }
        return "\(Int(value.rounded()))%"
    }

    private var ramPercent: Int? {
        guard let used = model.status?.memoryUsedBytes,
              let total = model.status?.memoryTotalBytes, total > 0 else { return nil }
        return Int((Double(used) * 100 / Double(total)).rounded())
    }

    private var ramText: String { ramPercent.map { "\($0)%" } ?? "—" }

    private var ramDetail: String {
        guard let used = model.status?.memoryUsedBytes,
              let total = model.status?.memoryTotalBytes, total > 0 else { return "" }
        return "\(used / 1_048_576) / \(total / 1_048_576) MB"
    }

}

@main
struct HappRouterApp: App {
    init() {
        if let resourceURL = Bundle.main.resourceURL {
            for file in ["Gilroy-Regular.ttf", "Gilroy-Medium.ttf", "Gilroy-SemiBold.ttf",
                         "Gilroy-Bold.ttf", "Gilroy-Extrabold.ttf"] {
                let url = resourceURL.appendingPathComponent("Fonts").appendingPathComponent(file)
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }
    var body: some Scene {
        WindowGroup("HappRouter") { ContentView() }
            .defaultSize(width: 1040, height: 800)
            .windowStyle(.hiddenTitleBar)
    }
}
