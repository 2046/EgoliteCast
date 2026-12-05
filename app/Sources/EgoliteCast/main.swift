import AppKit

@main
struct EgoliteCastMain {
    // NSApplication.delegate 是弱引用，这里拿住它。
    static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = AppConfig()
    private var relay: RelaySupervisor?
    private var runners: [SessionRunner] = []
    private var menu: StatusMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = loadConfig()

        let relay = RelaySupervisor(config: config)
        self.relay = relay
        relay.start()

        runners = config.sessions.map {
            SessionRunner(config: $0, socketPath: Home.socket.path,
                          defaultBundleID: config.defaultBundleID)
        }
        runners.forEach { $0.start() }

        menu = StatusMenu(config: config, relay: relay, runners: runners)
        menu?.install()

        NSLog("EgoliteCast 已启动，配置目录 \(Home.dir.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        runners.forEach { $0.stop() }
        relay?.stop()
    }
}
