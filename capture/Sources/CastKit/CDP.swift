import Foundation

/// 页面视口尺寸（CSS px）。内容区裁剪只需要这两个数。
struct ViewportInfo {
    let cssWidth: Double
    let cssHeight: Double
}

enum CDPLiteError: Error, CustomStringConvertible {
    case badURL(String)
    case list(String)
    case noTarget
    case evaluate(String)

    var description: String {
        switch self {
        case .badURL(let s): return "Invalid CDP address: \(s)"
        case .list(let s): return "Cannot read target list: \(s)"
        case .noTarget: return "No page target available in CDP"
        case .evaluate(let s): return "Cannot read viewport size: \(s)"
        }
    }
}

struct CDPTarget: Decodable {
    let type: String
    let title: String?
    let url: String?
    let webSocketDebuggerUrl: String?
}

/// 只做一件事：问一眼页面视口多大。
/// 用 URLSessionWebSocketTask 直接说 CDP 的 JSON 协议，不引第三方依赖。
func fetchViewport(cdp base: URL, timeout: TimeInterval = 3) async throws -> ViewportInfo {
    let conf = URLSessionConfiguration.ephemeral
    conf.timeoutIntervalForRequest = timeout
    let session = URLSession(configuration: conf)
    defer { session.invalidateAndCancel() }

    // cdp 可能直接就是某个 tab 的 ws://（Space 场景），那就跳过 /json/list。
    var wsURL: URL
    if let scheme = base.scheme?.lowercased(), scheme == "ws" || scheme == "wss" {
        wsURL = base
    } else {
        var listURL = base
        if !listURL.path.hasSuffix("/") { listURL.appendPathComponent("") }
        listURL.appendPathComponent("json/list")

        let (data, _) = try await session.data(from: listURL)
        let targets: [CDPTarget]
        do {
            targets = try JSONDecoder().decode([CDPTarget].self, from: data)
        } catch {
            throw CDPLiteError.list("\(error)")
        }
        guard let target = targets.first(where: { $0.type == "page" && $0.webSocketDebuggerUrl != nil }),
              let wsString = target.webSocketDebuggerUrl,
              let resolved = URL(string: wsString) else {
            throw CDPLiteError.noTarget
        }
        wsURL = resolved
    }

    let task = session.webSocketTask(with: wsURL)
    task.resume()
    defer { task.cancel(with: .normalClosure, reason: nil) }

    let expr = "JSON.stringify({w:innerWidth,h:innerHeight})"
    let command: [String: Any] = [
        "id": 1,
        "method": "Runtime.evaluate",
        "params": ["expression": expr, "returnByValue": true],
    ]
    let payload = try JSONSerialization.data(withJSONObject: command)
    try await task.send(.string(String(decoding: payload, as: UTF8.self)))

    let message = try await task.receive()
    let text: String
    switch message {
    case .string(let s): text = s
    case .data(let d): text = String(decoding: d, as: UTF8.self)
    @unknown default: throw CDPLiteError.evaluate("Unexpected message type")
    }

    guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let result = obj["result"] as? [String: Any],
          let inner = result["result"] as? [String: Any],
          let value = inner["value"] as? String,
          let vp = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
          let w = vp["w"] as? Double, let h = vp["h"] as? Double, w > 0, h > 0 else {
        throw CDPLiteError.evaluate(text)
    }
    return ViewportInfo(cssWidth: w, cssHeight: h)
}
