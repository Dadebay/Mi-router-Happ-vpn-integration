import Foundation

/// Bytes a network interface has carried, and the one-line text shown in the app and the notification.
struct Traffic: Codable, Equatable {
    var up: UInt64 = 0
    var down: UInt64 = 0

    /// 64-bit counters; getifaddrs only has 32-bit ones, which wrap after 4 GB.
    init?(interface name: String) {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(index)]
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &buffer, &size, nil, 0) == 0 else { return nil }
        let found = buffer.withUnsafeBytes { raw -> if_data64? in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                if header.ifm_type == 0x12, offset + MemoryLayout<if_msghdr2>.size <= size { // RTM_IFINFO2
                    return raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self).ifm_data
                }
                guard header.ifm_msglen > 0 else { return nil }
                offset += Int(header.ifm_msglen)
            }
            return nil
        }
        guard let found else { return nil }
        up = found.ifi_obytes
        down = found.ifi_ibytes
    }

    /// "↓ 1.2 MB/s  ↑ 80 KB/s  ·  Used 34 MB"; speed is the change since `previous`.
    func text(since previous: Traffic?, seconds: Double) -> String {
        return String(format: NSLocalizedString("stats", comment: ""), Self.speed(down, previous?.down, seconds),
                      Self.speed(up, previous?.up, seconds), Self.format(Double(up) + Double(down)))
    }

    static func speed(_ now: UInt64, _ before: UInt64?, _ seconds: Double) -> String {
        guard let before, now > before, seconds > 0 else { return format(0) }
        return format(Double(now - before) / seconds)
    }

    private static func format(_ bytes: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowsNonnumericFormatting = false
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: Int64(bytes))
    }
}
