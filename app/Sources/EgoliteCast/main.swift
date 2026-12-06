import AppKit
import CoreGraphics

@main
struct EgoliteCastMain {
    // NSApplication.delegate 是弱引用，这里拿住它。
    static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        // 要有 Dock 图标：accessory → regular。仍然常驻菜单栏，不占 Dock 窗口。
        app.setActivationPolicy(.regular)
        installMainMenu()
        app.run()
    }

    /// Dock 应用被激活时顶部菜单栏不能是空的，但也不需要一堆空菜单，只建 App 菜单。
    private static func installMainMenu() {
        let name = "EgoliteCast"
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()

        let about = NSMenuItem(title: "About \(name)",
                               action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                               keyEquivalent: "")
        about.target = NSApp
        appMenu.addItem(about)

        appMenu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit \(name)",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        quit.target = NSApp
        appMenu.addItem(quit)

        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = AppConfig()
    private var relay: RelaySupervisor?
    /// 按需起来的采集会话。同一时间只采一路：新的请求会把旧的全部停掉。
    private var runners: [SessionRunner] = []
    private var menu: StatusMenu?
    private var watch: WatchListener?
    private var unwatch: UnwatchListener?
    /// 最近一次 watch 请求（requestId 越大越新），用来防止旧的 unwatch 停掉新起的采集。
    private var lastWatch: (requestId: Int64, spaceID: String)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = loadConfig()
        // 从另一台机器该打开的地址（绑通配地址时换成主网卡 IP）。
        NSLog("viewer address: %@", AppAddress.viewerBase(listen: config.listen).absoluteString)

        let relay = RelaySupervisor(config: config)
        self.relay = relay
        relay.start()

        // 不再自动起配置里的会话：等观众在首页点卡片（relay 写 watch.json）再采。
        menu = StatusMenu(config: config, relay: relay, runners: runners)
        menu?.install()

        watch = WatchListener { [weak self] req in self?.handleWatch(req) }
        watch?.start()

        unwatch = UnwatchListener { [weak self] req in self?.handleUnwatch(req) }
        unwatch?.start()

        NSLog("EgoliteCast started; config at \(Home.dir.path); waiting for watch requests")
    }

    func applicationWillTerminate(_ notification: Notification) {
        watch?.stop()
        unwatch?.stop()
        runners.forEach { $0.stop() }
        relay?.stop()
    }

    /// 处理一条「开始投送」请求：激活 ego → 认窗口 → 起采集 → 写 relay 会话。
    private func handleWatch(_ req: WatchRequest) {
        NSLog("[watch] %@ window=%d", req.spaceID, req.windowID)
        lastWatch = (req.requestId ?? 0, req.spaceID)

        // 这一路已经在采：直接复用。重启会打断现有观众的流，新弹窗还要多等几秒。
        if runners.contains(where: { $0.config.id == req.spaceID }) {
            NSLog("[watch] %@ already capturing, reuse", req.spaceID)
            addRelaySession(id: req.spaceID, account: "space", cdp: req.ws)
            return
        }

        guard let port = URL(string: req.ws)?.port,
              let pid = SessionRunner.pidForPort(port) else {
            failWatch(req, "ego lite is not running")
            return
        }

        // 1) 把 ego lite 激活；跨 Space 时系统不一定允许切过来，所以随后还要验一次
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
        }

        var windowID = WindowLocator.findWindow(pid: pid, bounds: req.bounds, title: req.title)
        if windowID == nil {
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
                windowID = WindowLocator.findWindow(pid: pid, bounds: req.bounds, title: req.title)
                if windowID != nil { break }
            }
        }

        guard let wid = windowID else {
            failWatch(req, "Window not found (minimized or closed)")
            return
        }

        // 2) 只采这一路
        runners.forEach { $0.stop() }
        runners.removeAll()

        let cfg = SessionConfig(id: req.spaceID, account: "space", cdp: req.ws,
                                bundleID: nil, pid: pid, profile: nil)
        let runner = SessionRunner(config: cfg, socketPath: Home.socket.path,
                                   defaultBundleID: config.defaultBundleID, windowID: Int(wid))
        runners = [runner]
        runner.start()
        menu?.setRunners(runners)

        // 3) 让 relay 认识这个会话（保留已有条目）
        addRelaySession(id: req.spaceID, account: "space", cdp: req.ws)
        NSLog("[watch] %@ capturing window %d (pid %d)", req.spaceID, wid, pid)
    }

    /// 关掉观看浮层：停掉这个 Space 的采集（relay-sessions.json 里的条目留着，下次 watch 会重新起）。
    private func handleUnwatch(_ req: UnwatchRequest) {
        // 更新的一次 watch 已经覆盖这条 unwatch 时不要动它，否则会把刚起来的采集停掉。
        if let latest = lastWatch, latest.spaceID == req.spaceID, latest.requestId > req.requestID {
            NSLog("[unwatch] %@ 已被更新的 watch 覆盖，忽略", req.spaceID)
            return
        }
        let before = runners.count
        for runner in runners where runner.config.id == req.spaceID {
            runner.stop()
        }
        runners.removeAll { $0.config.id == req.spaceID }
        guard runners.count != before else { return }
        menu?.setRunners(runners)
        NSLog("[unwatch] %@ stopped", req.spaceID)
    }

    /// 起不来时写 watch-error.json，relay 会把这句话带回卡片上。
    private func failWatch(_ req: WatchRequest, _ message: String) {
        NSLog("[watch] %@ failed: %@", req.spaceID, message)
        let payload: [String: String] = ["spaceId": req.spaceID, "error": message]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else { return }
        let path = Home.dir.appendingPathComponent("watch-error.json")
        try? data.write(to: path)
    }

    /// 往 relay-sessions.json 追加/更新一条，保留别人写的条目。
    private func addRelaySession(id: String, account: String, cdp: String) {
        var rows: [[String: Any]] = []
        if let data = try? Data(contentsOf: Home.relaySessions),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rows = existing.filter { ($0["id"] as? String) != id }
        }
        rows.append(["id": id, "account": account, "cdp": cdp])
        if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: Home.relaySessions)
        }
    }

    /// 点 Dock 图标、又没有其它窗口时，把状态栏菜单弹出来，让点击有反馈。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { menu?.showFromStatusItem() }
        return true
    }
}

// MARK: - 观看请求

/// relay 在观众点卡片后写到 ~/EgoliteCast/watch.json 的请求。
struct WatchRequest: Decodable {
    struct Bounds: Decodable {
        let left: Double
        let top: Double
        let width: Double
        let height: Double
    }

    let requestId: Int64?
    let spaceId: String
    let windowId: Int
    let targetId: String
    let title: String?
    let url: String?
    let ws: String
    let bounds: Bounds?

    var spaceID: String { spaceId }
    var windowID: Int { windowId }
}

/// 每秒看一次 watch.json（内容变了才算新请求），避免整目录扫描和 mtime 精度问题。
final class WatchListener {
    private let handler: (WatchRequest) -> Void
    private let path = Home.dir.appendingPathComponent("watch.json")
    private var timer: Timer?
    private var lastRequestID: Int64?
    private var lastData: Data?

    init(handler: @escaping (WatchRequest) -> Void) {
        self.handler = handler
    }

    func start() {
        // 0.2 秒一次：点卡片到出画面，这一环原来要等最多 1.2 秒。
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer?.tolerance = 0.05
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        guard let data = try? Data(contentsOf: path) else { return }
        guard let req = try? JSONDecoder().decode(WatchRequest.self, from: data) else { return }
        // relay 每次都会带一个新的 requestId：同一个 Space 连点两次也要重新处理。
        if let id = req.requestId {
            guard id != lastRequestID else { return }
            lastRequestID = id
        } else {
            guard data != lastData else { return }
        }
        lastData = data
        handler(req)
    }
}

/// ~/EgoliteCast/unwatch.json 的监听，逻辑和 WatchListener 一样（按 requestId 判新）。
struct UnwatchRequest: Decodable {
    let requestId: Int64?
    let spaceId: String

    var spaceID: String { spaceId }
    var requestID: Int64 { requestId ?? 0 }
}

final class UnwatchListener {
    private let handler: (UnwatchRequest) -> Void
    private let path = Home.dir.appendingPathComponent("unwatch.json")
    private var timer: Timer?
    private var lastRequestID: Int64?

    init(handler: @escaping (UnwatchRequest) -> Void) {
        self.handler = handler
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer?.tolerance = 0.05
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        guard let data = try? Data(contentsOf: path),
              let req = try? JSONDecoder().decode(UnwatchRequest.self, from: data) else { return }
        if let id = req.requestId {
            guard id != lastRequestID else { return }
            lastRequestID = id
        }
        handler(req)
    }
}

// MARK: - 找窗口

/// 用 CGWindowList 按 bounds（±4px）认窗口，认不到再按标题。
/// 先找在屏窗口；ego 的其它 Space 窗口在桌面之外（on=false），所以再退回全量窗口。
enum WindowLocator {
    static func findWindow(pid: Int32, bounds: WatchRequest.Bounds?, title: String?) -> UInt32? {
        find(pid: pid, bounds: bounds, title: title, onScreenOnly: true)
            ?? find(pid: pid, bounds: bounds, title: title, onScreenOnly: false)
    }

    private static func find(pid: Int32, bounds: WatchRequest.Bounds?, title: String?,
                             onScreenOnly: Bool) -> UInt32? {
        let opts: CGWindowListOption = onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var byTitle: UInt32?
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
            guard (info[kCGWindowLayer as String] as? Int) == 0 else { continue }
            guard let number = info[kCGWindowNumber as String] as? UInt32 else { continue }
            guard let rect = windowRect(info), rect.width >= 100, rect.height >= 100 else { continue }

            if let b = bounds, matches(rect, b) {
                return number
            }
            if byTitle == nil, let t = title, !t.isEmpty,
               let name = info[kCGWindowName as String] as? String, name == t {
                byTitle = number
            }
        }
        return byTitle
    }

    private static func windowRect(_ info: [String: Any]) -> CGRect? {
        guard let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        guard let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// CDP 给的 bounds 和 CGWindowList 的应该在几像素内一致。
    private static func matches(_ rect: CGRect, _ b: WatchRequest.Bounds) -> Bool {
        abs(rect.origin.x - b.left) <= 4 && abs(rect.origin.y - b.top) <= 4 &&
            abs(rect.width - b.width) <= 4 && abs(rect.height - b.height) <= 4
    }
}
