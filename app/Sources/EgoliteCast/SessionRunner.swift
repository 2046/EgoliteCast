import Foundation
import Darwin
import CoreGraphics
import CastKit

/// 一路会话：找到目标窗口 → 起采集 → 断了就重来。
final class SessionRunner {
    let config: SessionConfig
    private let socketPath: String
    private let defaultBundleID: String
    private var engine: CaptureEngine?
    private var task: Task<Void, Never>?
    private var streamFailed = false
    /// 当前档位。菜单里切了之后优先于 config.profile，下次重建采集时生效。
    private var profileRaw: String?

    private(set) var status = "Waiting for target"
    private(set) var snapshot: CaptureSnapshot?
    var onUpdate: (() -> Void)?

    /// 直接指定窗口 id（Space 场景由宿主按 bounds 认好窗口）。
    private let pinnedWindowID: Int?

    init(config: SessionConfig, socketPath: String, defaultBundleID: String, windowID: Int? = nil) {
        self.config = config
        self.socketPath = socketPath
        self.defaultBundleID = defaultBundleID
        self.profileRaw = config.profile
        self.pinnedWindowID = windowID
    }

    /// 当前生效的档位（sharp / smooth）。
    var profile: CaptureProfile { CaptureProfile.parse(profileRaw) }

    /// 切档位：只换采集参数，重启当前会话的采集让它生效。
    func setProfile(_ p: CaptureProfile) {
        guard p != profile else { return }
        profileRaw = p.rawValue
        restart()
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.loop() }
    }

    func restart() {
        task?.cancel()
        task = nil
        let old = engine
        engine = nil
        Task { [weak self] in
            await old?.stop()
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.start()
        }
    }

    func stop() {
        // 只取消 task；engine.stop() 由 loop 退出时统一做。
        // 两处同时 stop 同一路 SCStream 会触发 libdispatch 崩溃（已踩过）。
        task?.cancel()
        task = nil
        engine = nil
    }

    private func loop() async {
        while !Task.isCancelled {
            streamFailed = false
            let (query, pid) = target()
            var cfg = CaptureConfig()
            cfg.query = query
            // Space 会话是钉死窗口的：ego 的其它 Space 就在桌面之外，也该照采。
            // 只有按 pid/bundle 找窗口的旧会话才要求在屏。
            cfg.query.requireOnScreen = pinnedWindowID == nil
            cfg.socketPath = socketPath
            cfg.session = config.id
            cfg.account = config.account
            cfg.cdpURL = config.cdp.flatMap(URL.init(string:))
            cfg.contentOnly = cfg.cdpURL != nil
            // 档位：sharp 的四个数字与 CaptureConfig 默认值完全一致，smooth 只降上限和码率。
            let p = profile
            cfg.maxWidth = p.maxWidth
            cfg.maxHeight = p.maxHeight
            cfg.fps = p.fps
            cfg.bitrate = p.bitrate
            cfg.profile = p.rawValue

            let engine = CaptureEngine(config: cfg)
            engine.onSnapshot = { [weak self] s in
                guard let self else { return }
                self.snapshot = s
                self.setStatus("Live · \(s.app) \(s.width)×\(s.height)")
            }
            engine.onStreamStop = { [weak self] msg in
                self?.streamFailed = true
                self?.setStatus("Capture stopped: \(msg)")
            }

            do {
                try await engine.start()
                self.engine = engine
                setStatus("Live")
                while !Task.isCancelled && !streamFailed && isAlive(pid) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    // 非 Space 会话：窗口最小化或切走后 ScreenCaptureKit 不再出帧，主动重启等待。
                    // Space 会话钉的是 ego 窗口，其它 Space 本来就在桌面之外，要一直采。
                    let win = engine.snapshot.windowID
                    if pinnedWindowID == nil, win > 0, !isOnScreen(win) {
                        setStatus("Window is off-screen, waiting")
                        break
                    }
                }
                await engine.stop()
                self.engine = nil
            } catch {
                self.engine = nil
                NSLog("[%@] capture failed to start: %@", config.id, "\(error)")
                setStatus("Waiting for window (\(short(error)))")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// 优先用 CDP 端口对应的进程 pid；找不到就按 bundle id 选窗口。
    private func target() -> (WindowQuery, Int32?) {
        if let w = pinnedWindowID {
            var q = WindowQuery(pid: config.pid, windowID: w)
            q.requireOnScreen = false
            return (q, config.pid)
        }
        if let p = config.pid {
            return (WindowQuery(pid: p), p)
        }
        if let cdp = config.cdp, let port = URL(string: cdp)?.port,
           let p = SessionRunner.pidForPort(port) {
            return (WindowQuery(pid: p), p)
        }
        return (WindowQuery(bundleID: config.bundleID ?? defaultBundleID), nil)
    }

    /// 按监听端口找进程 pid（宿主要用它定位 ego lite）。
    static func pidForPort(_ port: Int) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            if let pid = Int32(line.trimmingCharacters(in: .whitespaces)) { return pid }
        }
        return nil
    }

    private func isOnScreen(_ windowID: Int) -> Bool {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        return list.contains { ($0[kCGWindowNumber as String] as? Int) == windowID }
    }

    private func isAlive(_ pid: Int32?) -> Bool {
        guard let pid else { return true }
        return kill(pid, 0) == 0
    }

    private func short(_ error: Error) -> String {
        let text = "\(error)"
        return text.count > 60 ? String(text.prefix(60)) + "…" : text
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.status = text
            self.onUpdate?()
        }
    }
}
