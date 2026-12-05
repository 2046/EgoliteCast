import Foundation

struct SessionConfig: Codable {
    var id: String
    var account: String
    var cdp: String?
    var bundleID: String?
    /// 固定 pid（调试用）。正常留空，按 CDP 端口找。
    var pid: Int32?
}

struct AppConfig: Codable {
    var listen = "127.0.0.1:8787"
    var authn = "none"
    var defaultBundleID = "com.citrolabs.ego.lite"
    var sessions: [SessionConfig] = [
        SessionConfig(id: "me", account: "me", cdp: "http://127.0.0.1:9333",
                      bundleID: nil, pid: nil),
    ]

    enum CodingKeys: String, CodingKey {
        case listen, authn, defaultBundleID, sessions
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listen = try c.decodeIfPresent(String.self, forKey: .listen) ?? listen
        authn = try c.decodeIfPresent(String.self, forKey: .authn) ?? authn
        defaultBundleID = try c.decodeIfPresent(String.self, forKey: .defaultBundleID) ?? defaultBundleID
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
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(AppConfig()).write(to: Home.configFile)
            writeRelaySessions(AppConfig())
            return AppConfig()
        }
        let data = try Data(contentsOf: Home.configFile)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        writeRelaySessions(config)
        return config
    } catch {
        NSLog("EgoliteCast failed to read config: \(error)")
        return AppConfig()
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
