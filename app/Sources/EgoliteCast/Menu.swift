import AppKit

final class StatusMenu: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let config: AppConfig
    private let relay: RelaySupervisor
    private let runners: [SessionRunner]
    private let menu = NSMenu()

    init(config: AppConfig, relay: RelaySupervisor, runners: [SessionRunner]) {
        self.config = config
        self.relay = relay
        self.runners = runners
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
    }

    func install() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "rectangle.on.rectangle",
                                   accessibilityDescription: "EgoliteCast")
            button.image?.isTemplate = true
        }
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: headerTitle(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if !CGPreflightScreenCaptureAccess() {
            let grant = NSMenuItem(title: "授予屏幕录制权限…", action: #selector(grantPermission), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }

        menu.addItem(.separator())

        for (index, runner) in runners.enumerated() {
            if runners.count == 1 {
                addSessionItems(to: menu, runner: runner, index: index)
            } else {
                let sub = NSMenu()
                addSessionItems(to: sub, runner: runner, index: index)
                let item = NSMenuItem(title: runner.config.id + " · " + runner.status, action: nil, keyEquivalent: "")
                item.submenu = sub
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let restart = NSMenuItem(title: "重新开始采集", action: #selector(restartCapture), keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)

        let folder = NSMenuItem(title: "打开配置目录", action: #selector(openConfigDir), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 EgoliteCast", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func addSessionItems(to menu: NSMenu, runner: SessionRunner, index: Int) {
        let label = runner.snapshot.map { "\($0.app) · \($0.width)×\($0.height) · \($0.fps)fps" } ?? runner.status
        let status = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let open = NSMenuItem(title: "打开查看页", action: #selector(openViewer(_:)), keyEquivalent: "")
        open.target = self
        open.tag = index
        menu.addItem(open)

        let copy = NSMenuItem(title: "复制查看链接", action: #selector(copyLink(_:)), keyEquivalent: "")
        copy.target = self
        copy.tag = index
        menu.addItem(copy)
    }

    private func headerTitle() -> String {
        let live = runners.contains { $0.status.hasPrefix("采集中") }
        let relayText = relay.running ? "relay 运行中" : "relay 未运行"
        return "EgoliteCast — \(live ? "采集中" : "空闲") · \(relayText)"
    }

    private func viewerURL(for index: Int) -> URL {
        let id = runners[index].config.id
        return relay.viewerURL.appendingPathComponent("s/" + id)
    }

    @objc private func openViewer(_ sender: NSMenuItem) {
        guard sender.tag < runners.count else { return }
        NSWorkspace.shared.open(viewerURL(for: sender.tag))
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard sender.tag < runners.count else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(viewerURL(for: sender.tag).absoluteString, forType: .string)
    }

    @objc private func restartCapture() {
        runners.forEach { $0.restart() }
    }

    @objc private func openConfigDir() {
        try? Home.ensure()
        NSWorkspace.shared.open(Home.dir)
    }

    @objc private func grantPermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
