import AppKit

final class StatusMenu: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private var config: AppConfig
    private let relay: RelaySupervisor
    private var runners: [SessionRunner]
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

    /// 采集会话是按需起来的（观众点卡片），起来了就把菜单里的列表换掉。
    func setRunners(_ list: [SessionRunner]) {
        runners = list
    }

    /// 点 Dock 图标时把状态栏菜单弹出来（没有其它窗口可显时用这个给反馈）。
    func showFromStatusItem() {
        statusItem.button?.performClick(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: headerTitle(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if !CGPreflightScreenCaptureAccess() {
            let grant = NSMenuItem(title: "Grant Screen Recording Access…", action: #selector(grantPermission), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }

        // 从另一台机器打开时用这个地址；点击复制。
        let base = AppAddress.viewerBase(listen: config.listen)
        let address = NSMenuItem(title: "Address: \(base.absoluteString)", action: #selector(copyAddress), keyEquivalent: "")
        address.target = self
        menu.addItem(address)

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

        let restart = NSMenuItem(title: "Restart Capture", action: #selector(restartCapture), keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)

        let folder = NSMenuItem(title: "Open Config Folder", action: #selector(openConfigDir), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit EgoliteCast", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func addSessionItems(to menu: NSMenu, runner: SessionRunner, index: Int) {
        let label = runner.snapshot.map { "\($0.app) · \($0.width)×\($0.height) · \($0.fps)fps" } ?? runner.status
        let status = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let open = NSMenuItem(title: "Open Viewer", action: #selector(openViewer(_:)), keyEquivalent: "")
        open.target = self
        open.tag = index
        menu.addItem(open)

        let copy = NSMenuItem(title: "Copy Viewer Link", action: #selector(copyLink(_:)), keyEquivalent: "")
        copy.target = self
        copy.tag = index
        menu.addItem(copy)

        // 档位子菜单：Quality ▸ Sharp / Smooth，当前档打勾
        let quality = NSMenuItem(title: "Quality", action: nil, keyEquivalent: "")
        let qualityMenu = NSMenu()
        for profile in CaptureProfile.allCases {
            let item = NSMenuItem(title: profile.title, action: #selector(setQuality(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.representedObject = profile.rawValue
            item.state = runner.profile == profile ? .on : .off
            qualityMenu.addItem(item)
        }
        quality.submenu = qualityMenu
        menu.addItem(quality)
    }

    private func headerTitle() -> String {
        let live = runners.contains { $0.status.hasPrefix("采集中") }
        let relayText = relay.running ? "relay running" : "relay stopped"
        return "EgoliteCast — \(live ? "Live" : "Idle") · \(relayText)"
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

    @objc private func copyAddress() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(AppAddress.viewerBase(listen: config.listen).absoluteString, forType: .string)
    }

    @objc private func restartCapture() {
        runners.forEach { $0.restart() }
    }

    /// 切采集档位：重启该会话的采集，并把档位写回 config.json。
    @objc private func setQuality(_ sender: NSMenuItem) {
        guard sender.tag < runners.count,
              let raw = sender.representedObject as? String else { return }
        let target = CaptureProfile.parse(raw)
        guard target != runners[sender.tag].profile else { return }
        runners[sender.tag].setProfile(target)
        if sender.tag < config.sessions.count {
            config.sessions[sender.tag].profile = target.rawValue
            saveConfig(config)
        }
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
