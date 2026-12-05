import Foundation

struct UsageError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct Options {
    var list = false
    var pid: Int32?
    var title: String?
    var bundleID: String?
    var seconds: Double = 5
    var fps = 30
    var maxWidth = 1920
    var maxHeight = 1200
    var bitrate = 8_000_000
    var outPath: String?
    var socketPath: String?
    var session = "s1"
    var account = ""
    var metricsPath: String?
    var cdpURL: URL?
    var fullWindow = false

    static let usage = """
    用法: egolite-capture [选项]

    选择窗口（至少一个）：
      --pid <n>              目标进程 PID
      --bundle-id <id>       bundle id，例如 com.citrolabs.ego.lite
      --title <子串>         窗口标题或应用名包含该子串（忽略大小写）
      --list                 列出所有可采集窗口后退出

    采集：
      --seconds <n>          采集时长，默认 5
      --fps <n>              目标帧率，默认 30
      --max-width <n>        像素宽度上限，默认 1920
      --max-height <n>       像素高度上限，默认 1200
      --bitrate-bps <n>      平均码率，默认 8000000
      --out <path>           输出 .h264（Annex B），默认临时目录
      --socket <path>        输出到 relay 的 Unix socket（优先于 --out）
      --session <id>         会话 id，relay 据此分发；默认 s1
      --account <name>       账户标识，随 hello 一起上报
      --metrics <path>       把结果 JSON 同时写到该路径

    内容区：
      --cdp <url>            Ego/Chrome 的调试地址，例如 http://127.0.0.1:9333
                             给了就只采页面内容区，裁掉浏览器工具栏
      --full-window          即使给了 --cdp 也采整窗
    """

    static func parse(_ argv: [String]) throws -> Options {
        var o = Options()
        var i = 1

        func next(_ flag: String) throws -> String {
            i += 1
            guard i < argv.count else { throw UsageError(message: "\(flag) 缺少参数") }
            return argv[i]
        }
        func int(_ flag: String, _ v: String) throws -> Int {
            guard let n = Int(v) else { throw UsageError(message: "\(flag) 需要整数，收到 \(v)") }
            return n
        }

        while i < argv.count {
            switch argv[i] {
            case "--list":
                o.list = true
            case "--pid":
                let n = try int("--pid", try next("--pid"))
                guard let p = Int32(exactly: n) else { throw UsageError(message: "--pid 超出范围") }
                o.pid = p
            case "--title":
                o.title = try next("--title")
            case "--bundle-id":
                o.bundleID = try next("--bundle-id")
            case "--seconds":
                let v = try next("--seconds")
                guard let d = Double(v), d > 0 else { throw UsageError(message: "--seconds 需要正数") }
                o.seconds = d
            case "--fps":
                o.fps = try int("--fps", try next("--fps"))
            case "--max-width":
                o.maxWidth = try int("--max-width", try next("--max-width"))
            case "--max-height":
                o.maxHeight = try int("--max-height", try next("--max-height"))
            case "--bitrate-bps":
                o.bitrate = try int("--bitrate-bps", try next("--bitrate-bps"))
            case "--out":
                o.outPath = try next("--out")
            case "--socket":
                o.socketPath = try next("--socket")
            case "--session":
                o.session = try next("--session")
            case "--account":
                o.account = try next("--account")
            case "--metrics":
                o.metricsPath = try next("--metrics")
            case "--cdp":
                let v = try next("--cdp")
                guard let u = URL(string: v), u.scheme != nil else {
                    throw UsageError(message: "--cdp 需要 http://host:port")
                }
                o.cdpURL = u
            case "--full-window":
                o.fullWindow = true
            case "-h", "--help":
                print(usage)
                exit(0)
            default:
                throw UsageError(message: "未知参数 \(argv[i])")
            }
            i += 1
        }

        if !o.list && o.pid == nil && o.title == nil && o.bundleID == nil {
            throw UsageError(message: "需要 --pid / --bundle-id / --title 之一，或 --list")
        }
        return o
    }
}
