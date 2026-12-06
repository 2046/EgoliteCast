import Foundation

/// 把 relay 作为子进程管起来。app 退出时一起收掉。
final class RelaySupervisor {
    private let config: AppConfig
    private let binary: URL
    private let viewerDir: URL
    private var process: Process?
    private var stopping = false
    private(set) var running = false
    var onStateChange: (() -> Void)?

    init(config: AppConfig) {
        self.config = config
        let env = ProcessInfo.processInfo.environment
        let res = Bundle.main.resourceURL
        let fallback = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let base = res ?? fallback
        binary = env["APPCAST_RELAY"].map { URL(fileURLWithPath: $0) }
            ?? base.appendingPathComponent("egolite-relay")
        viewerDir = env["APPCAST_VIEWER"].map { URL(fileURLWithPath: $0) }
            ?? base.appendingPathComponent("viewer")
    }

    /// 首页 Space 列表要枚举 ego 的窗口，relay 需要知道 CDP 地址。
    private var cdpBase: String {
        if let cdp = config.sessions.compactMap({ $0.cdp }).first(where: { $0.hasPrefix("http") }) {
            return cdp
        }
        return "http://127.0.0.1:9333"
    }

    var viewerURL: URL {
        URL(string: "http://\(config.listen)/") ?? URL(string: "http://127.0.0.1:8787/")!
    }

    func start() {
        guard process == nil else { return }
        stopping = false

        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            NSLog("relay binary not found: \(binary.path)")
            return
        }

        let p = Process()
        p.executableURL = binary
        p.arguments = [
            "-listen", config.listen,
            "-web", viewerDir.path,
            "-authn", config.authn,
            "-sessions", Home.relaySessions.path,
            "-socket", Home.socket.path,
            "-cdp-base", cdpBase,
            "-ice", Home.iceFile.path,
        ]
        p.standardOutput = logHandle()
        p.standardError = logHandle()
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.running = false
            self.process = nil
            self.onStateChange?()
            if !self.stopping {
                NSLog("relay exited (status \(proc.terminationStatus)); restarting in 2s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.start()
                }
            }
        }
        do {
            try p.run()
            process = p
            running = true
            onStateChange?()
        } catch {
            NSLog("relay failed to start: \(error)")
        }
    }

    func stop() {
        stopping = true
        process?.terminate()
        process = nil
        running = false
    }

    private func logHandle() -> FileHandle? {
        try? Home.ensure()
        if !FileManager.default.fileExists(atPath: Home.logFile.path) {
            FileManager.default.createFile(atPath: Home.logFile.path, contents: nil)
        }
        let h = try? FileHandle(forWritingTo: Home.logFile)
        h?.seekToEndOfFile()
        return h
    }
}
