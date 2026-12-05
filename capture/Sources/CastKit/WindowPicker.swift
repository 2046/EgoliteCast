import Foundation
import ScreenCaptureKit

public struct WindowQuery {
    public var pid: Int32?
    public var bundleID: String?
    public var title: String?

    public init(pid: Int32? = nil, bundleID: String? = nil, title: String? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.title = title
    }

    public var isEmpty: Bool { pid == nil && bundleID == nil && title == nil }

    public var description: String {
        [pid.map { "pid=\($0)" }, bundleID.map { "bundle=\($0)" }, title.map { "title=\($0)" }]
            .compactMap { $0 }.joined(separator: " ")
    }
}

public enum PickError: Error, CustomStringConvertible {
    case noMatch(String)
    case tooSmall

    public var description: String {
        switch self {
        case .noMatch(let what): return "没有匹配的窗口：\(what)"
        case .tooSmall: return "匹配到的窗口太小，拒绝采集"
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
        if let pid = q.pid, app.processID != pid { return false }
        if let bid = q.bundleID, app.bundleIdentifier != bid { return false }
        if let t = q.title {
            let hay = "\(w.title ?? "") \(app.applicationName)"
            if hay.range(of: t, options: .caseInsensitive) == nil { return false }
        }
        return w.frame.width >= 32 && w.frame.height >= 32
    }

    // 优先在屏上的窗口：屏外的窗口常常采不到帧。同组里再取面积最大的。
    candidates.sort { a, b in
        if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
        return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
    }

    guard let chosen = candidates.first else {
        throw PickError.noMatch(q.description)
    }
    if !chosen.isOnScreen {
        logStderr("警告：窗口不在屏上（最小化或在别的 Space），大概率采不到帧")
    }
    if chosen.frame.width < 64 || chosen.frame.height < 64 { throw PickError.tooSmall }
    return chosen
}
