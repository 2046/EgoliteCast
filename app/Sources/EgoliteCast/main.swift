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

        NSLog("EgoliteCast started; config at \(Home.dir.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        runners.forEach { $0.stop() }
        relay?.stop()
    }

    /// 点 Dock 图标、又没有其它窗口时，把状态栏菜单弹出来，让点击有反馈。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { menu?.showFromStatusItem() }
        return true
    }
}
