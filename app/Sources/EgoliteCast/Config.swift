import Foundation

struct SessionConfig: Codable {
    var id: String
    var account: String
    var cdp: String?
    var bundleID: String?
    /// 固定 pid（调试用）。正常留空，按 CDP 端口找。
    var pid: Int32?
    /// 采集档位："sharp" / "smooth"。缺省（或旧配置文件没这个键）当 sharp。
    var profile: String? = nil
}

/// WebRTC ICE 服务器（STUN/TURN）。`urls` 允许写一个字符串或字符串数组。
struct ICEServer: Codable {
    var urls: [String]
    var username: String?
    var credential: String?

    enum CodingKeys: String, CodingKey { case urls, username, credential }

    init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let one = try? c.decode(String.self, forKey: .urls) {
            urls = [one]
        } else {
            urls = try c.decode([String].self, forKey: .urls)
        }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }

    /// 默认只放 STUN：跨网络打洞用，不转发流量。国内几条是社区维护的，不可用就删掉。
    static let defaults: [ICEServer] = [
        ICEServer(urls: ["stun:stun.cloudflare.com:3478"]),
        ICEServer(urls: ["stun:stun.l.google.com:19302"]),
        ICEServer(urls: ["stun:stun.miwifi.com:3478"]),
        ICEServer(urls: ["stun:stun.chat.bilibili.com:3478"]),
        ICEServer(urls: ["stun:stun.hitv.com:3478"]),
    ]
}

/// 采集档位。
///
/// sharp 就是改动前 CaptureConfig 的默认数字，一个都没改；smooth 只降 maxWidth / maxHeight / bitrate，fps 两档都是 30。
enum CaptureProfile: String, CaseIterable {
    case sharp
    case smooth

    /// 读字符串，认不出来（含 nil）一律回 sharp。
    static func parse(_ raw: String?) -> CaptureProfile {
        guard let raw, let p = CaptureProfile(rawValue: raw.lowercased()) else { return .sharp }
        return p
    }

    var title: String {
        switch self {
        case .sharp: return "Sharp"
        case .smooth: return "Smooth"
        }
    }

    // 采集输出上限 1366×768，按 1x 像素输出。源窗口不动（ego 不让改窗口尺寸），
    // 观众端弹窗跟着实际流的宽高比走，不留黑边。
    var maxWidth: Int { self == .sharp ? 1366 : 1280 }
    var maxHeight: Int { self == .sharp ? 768 : 800 }
    var fps: Int { 30 }
    var bitrate: Int { self == .sharp ? 8_000_000 : 3_000_000 }
}

struct AppConfig: Codable {
    /// 默认对所有网卡监听：装上就能从另一台机器打开，不用先改配置。
    /// 只在本机用的话可以改回 "127.0.0.1:8787"。
    var listen = "0.0.0.0:8787"
    var authn = "none"
    var defaultBundleID = "com.citrolabs.ego.lite"
    /// WebRTC 打洞用的 STUN/TURN。缺省（旧配置没这个键）用内置的 STUN 列表。
    var iceServers: [ICEServer] = ICEServer.defaults
    var sessions: [SessionConfig] = [
        SessionConfig(id: "me", account: "me", cdp: "http://127.0.0.1:9333",
                      bundleID: nil, pid: nil),
    ]

    enum CodingKeys: String, CodingKey {
        case listen, authn, defaultBundleID, iceServers, sessions
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listen = try c.decodeIfPresent(String.self, forKey: .listen) ?? listen
        authn = try c.decodeIfPresent(String.self, forKey: .authn) ?? authn
        defaultBundleID = try c.decodeIfPresent(String.self, forKey: .defaultBundleID) ?? defaultBundleID
        iceServers = try c.decodeIfPresent([ICEServer].self, forKey: .iceServers) ?? iceServers
        sessions = try c.decodeIfPresent([SessionConfig].self, forKey: .sessions) ?? sessions
    }
}

enum Home {
    static var dir: URL {
        if let v = ProcessInfo.processInfo.environment["EGOLITECAST_HOME"], !v.isEmpty {
            return URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("EgoliteCast")
    }

    static var configFile: URL { dir.appendingPathComponent("config.json") }
    static var relaySessions: URL { dir.appendingPathComponent("relay-sessions.json") }
    static var iceFile: URL { dir.appendingPathComponent("ice.json") }
    static var socket: URL { dir.appendingPathComponent("capture.sock") }
    static var logFile: URL { dir.appendingPathComponent("egolitecast.log") }

    static func ensure() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

func loadConfig() -> AppConfig {
    do {
        try Home.ensure()
        if !FileManager.default.fileExists(atPath: Home.configFile.path) {
            let config = AppConfig()
            saveConfig(config)
            return config
        }
        let data = try Data(contentsOf: Home.configFile)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        // 旧配置文件没有 iceServers：写回去，让默认列表看得见、能改。
        if !String(decoding: data, as: UTF8.self).contains("\"iceServers\"") {
            saveConfig(config)
        } else {
            writeRelaySessions(config)
            writeIceServers(config)
        }
        return config
    } catch {
        NSLog("EgoliteCast failed to read config: \(error)")
        return AppConfig()
    }
}

/// 写回 ~/EgoliteCast/config.json（菜单里切档位用），顺手重写 relay 的会话文件。
func saveConfig(_ config: AppConfig) {
    do {
        try Home.ensure()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(config).write(to: Home.configFile)
        writeRelaySessions(config)
        writeIceServers(config)
    } catch {
        NSLog("EgoliteCast failed to save config: %@", "\(error)")
    }
}

/// relay 和观众端都读这一份 ICE 列表（STUN/TURN），避免两处维护。
func writeIceServers(_ config: AppConfig) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(config.iceServers) {
        try? data.write(to: Home.iceFile)
    }
}

/// relay 只认一个纯数组，从同一份配置派生出来，避免两处维护。
func writeRelaySessions(_ config: AppConfig) {
    let rows: [[String: Any]] = config.sessions.map { s in
        var row: [String: Any] = ["id": s.id, "account": s.account]
        if let cdp = s.cdp { row["cdp"] = cdp }
        return row
    }
    if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]) {
        try? data.write(to: Home.relaySessions)
    }
}
