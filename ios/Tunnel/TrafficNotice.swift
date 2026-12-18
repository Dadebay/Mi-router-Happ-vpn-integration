import Foundation
import Libbox
import UserNotifications

/// Keeps one silent notification with speed and data used, like the Android app's ongoing one.
final class TrafficNotice: @unchecked Sendable {
    private static let id = "traffic"
    /// iOS is not meant for per-second notification updates; the app itself shows those.
    private static let interval = 5
    private let queue = DispatchQueue(label: "traffic")
    private let timer: DispatchSourceTimer
    private var last: Traffic?

    init() {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(Self.interval))
        timer.setEventHandler { [weak self] in self?.update() }
        timer.resume()
    }

    private func update() {
        guard let now = Self.read(), now != last else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mine VPN"
        content.body = now.text(since: last, seconds: Double(Self.interval))
        content.interruptionLevel = .passive // no sound, banner or screen wake-up
        last = now
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.id, content: content, trigger: nil))
    }

    /// Waits for a running update, so none can appear after the notification was removed.
    func stop() {
        timer.cancel()
        queue.sync {}
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.id])
    }

    static func read() -> Traffic? {
        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ)), size = socklen_t(IFNAMSIZ)
        // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
        guard getsockopt(LibboxGetTunnelFileDescriptor(), 2, 2, &name, &size) == 0 else { return nil }
        return Traffic(interface: String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
}
