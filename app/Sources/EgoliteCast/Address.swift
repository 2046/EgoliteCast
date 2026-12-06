import Darwin
import Foundation

/// 绑定地址 → 观众端能用的地址。
///
/// 绑到通配地址（0.0.0.0）时，relay 对所有网卡都监听，但 `http://0.0.0.0:8787/`
/// 是没法交给浏览器的。这里换成这台机器主网卡的 IPv4；找不到再用 Bonjour 名，
/// 最后退 localhost，保证菜单里永远有一个能点的地址。
enum AppAddress {
    static func viewerBase(listen: String) -> URL {
        let bindHost = host(of: listen)
        let bindPort = port(of: listen)
        let usable: String
        switch bindHost {
        case "0.0.0.0", "::", "*", "":
            usable = primaryIPv4() ?? bonjourName() ?? "127.0.0.1"
        default:
            usable = bindHost
        }
        let hostPart = usable.contains(":") ? "[\(usable)]" : usable
        return URL(string: "http://\(hostPart):\(bindPort)/")
            ?? URL(string: "http://127.0.0.1:\(bindPort)/")!
    }

    private static func host(of listen: String) -> String {
        guard let i = listen.lastIndex(of: ":") else { return listen }
        return String(listen[..<i])
    }

    private static func port(of listen: String) -> String {
        guard let i = listen.lastIndex(of: ":") else { return "8787" }
        return String(listen[listen.index(after: i)...])
    }

    /// 主网卡 IPv4：优先 en*，跳过 utun/awdl 这类虚拟接口和 169.254 链路本地地址。
    static func primaryIPv4() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }

        var fallback: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw")
                || name.hasPrefix("bridge") || name.hasPrefix("gif") || name.hasPrefix("stf") {
                continue
            }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let addr = String(cString: buf)
            if addr.hasPrefix("169.254.") { continue }
            if name.hasPrefix("en") { return addr }
            if fallback == nil { fallback = addr }
        }
        return fallback
    }

    /// Bonjour 名（如 "abc-Mac-mini.local"）：局域网内的 Mac/iOS 默认都能解析。
    static func bonjourName() -> String? {
        let name = ProcessInfo.processInfo.hostName
        return name.isEmpty ? nil : name
    }
}
