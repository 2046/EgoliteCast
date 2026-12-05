import Foundation
import ScreenCaptureKit

public struct WindowQuery {
    public var pid: Int32?
    public var bundleID: String?
    public var title: String?
    /// 直接指定窗口 id（Space 场景：宿主已经按 bounds 认好了窗口）。
    public var windowID: Int?
    /// 只接受在屏窗口；没有就报错，不硬采（宿主 App 用它等窗口回来）。
    public var requireOnScreen = false

    public init(pid: Int32? = nil, bundleID: String? = nil, title: String? = nil, windowID: Int? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.title = title
        self.windowID = windowID
    }

    public var isEmpty: Bool { pid == nil && bundleID == nil && title == nil && windowID == nil }

    public var description: String {
        [pid.map { "pid=\($0)" }, bundleID.map { "bundle=\($0)" }, title.map { "title=\($0)" },
         windowID.map { "window=\($0)" }]
            .compactMap { $0 }.joined(separator: " ")
    }
}

public enum PickError: Error, CustomStringConvertible {
    case noMatch(String)
    case tooSmall

    public var description: String {
        switch self {
        case .noMatch(let what): return "No matching window: \(what)"
        case .tooSmall: return "Matched window is too small to capture"
        }
    }
}

public func listWindows(_ content: SCShareableContent) {
    let windows = content.windows.sorted {
        let a = $0.owningApplication?.applicationName ?? ""
        let b = $1.owningApplication?.applicationName ?? ""
        if a == b { return $0.windowID < $1.windowID }
        return a < b
    }
    print("窗口  pid      id       尺寸        应用 / 标题")
    for w in windows {
        let app = w.owningApplication
        let name = app?.applicationName ?? "?"
        let bid = app?.bundleIdentifier ?? "-"
        let frame = w.frame
        let size = String(format: "%4.0f×%-4.0f", frame.width, frame.height)
        print("      \(app?.processID ?? 0)\t\(w.windowID)\t\(size)\t\(w.isOnScreen ? "on " : "off")\t\(name) [\(bid)] \(w.title ?? "")")
    }
    print("共 \(windows.count) 个窗口")
}

func pickWindow(_ content: SCShareableContent, _ q: WindowQuery) throws -> SCWindow {
    var candidates = content.windows.filter { w in
        guard let app = w.owningApplication else { return false }
        if let want = q.windowID, w.windowID != want { return false }
        if let pid = q.pid, app.processID != pid { return false }
        if let bid = q.bundleID, app.bundleIdentifier != bid { return false }
        if let t = q.title {
            let hay = "\(w.title ?? "") \(app.applicationName)"
            if hay.range(of: t, options: .caseInsensitive) == nil { return false }
        }
        return w.frame.width >= 32 && w.frame.height >= 32
    }

    // 优先在屏上的窗口；ego 的其它 Space 在桌面之外，也能照常出帧。同组里再取面积最大的。
    candidates.sort { a, b in
        if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
        return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
    }

    if q.requireOnScreen {
        candidates = candidates.filter { $0.isOnScreen }
    }

    guard let chosen = candidates.first else {
        throw PickError.noMatch(q.description + (q.requireOnScreen ? " (no on-screen window: minimized or on another Space)" : ""))
    }
    if !chosen.isOnScreen {
        logStderr("Note: capturing an off-screen window (another Space); frames stall only if it is minimized")
    }
    if chosen.frame.width < 64 || chosen.frame.height < 64 { throw PickError.tooSmall }
    return chosen
}
