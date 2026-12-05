import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit

struct Summary: Encodable {
    struct WindowInfo: Encodable {
        let app: String
        let bundleID: String
        let pid: Int32
        let windowID: Int
        let title: String
        let framePt: [Double]
        let capturePx: [Int]
    }
    let window: WindowInfo
    let seconds: Double
    let requestedFps: Int
    let framesIn: Int
    let framesOut: Int
    let keyframes: Int
    let fpsIn: Double
    let fpsOut: Double
    let encodeMsP50: Double
    let encodeMsP95: Double
    let cpuPercent: Double
    let bytes: Int
    let output: String
}

private func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    let i = min(s.count - 1, max(0, Int((Double(s.count - 1) * p).rounded())))
    return (s[i] * 100).rounded() / 100
}

@main
struct AppCastCapture {
    static func main() async {
        // 命令行工具直接调 ScreenCaptureKit 会因为 WindowServer 连接未初始化而崩在
        // CGS_REQUIRE_INIT，先建 NSApplication 把这条连接建起来。
        _ = NSApplication.shared
        do {
            let options = try Options.parse(CommandLine.arguments)
            try await run(options)
        } catch let e as UsageError {
            FileHandle.standardError.write(Data("\(e.message)\n\n\(Options.usage)\n".utf8))
            exit(64)
        } catch let e as PickError {
            FileHandle.standardError.write(Data("\(e)\n".utf8))
            exit(3)
        } catch {
            FileHandle.standardError.write(Data("错误：\(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ o: Options) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            FileHandle.standardError.write(Data("""
            没有屏幕录制权限。
              1. 系统设置 → 隐私与安全性 → 屏幕录制
              2. 勾选当前终端（开发时）或 AppCast Capture（部署时）
              3. 重新运行
            """.utf8))
            _ = CGRequestScreenCaptureAccess()
            exit(2)
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if o.list {
            listWindows(content)
            return
        }

        let window = try pickWindow(content, o)
        let app = window.owningApplication

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(max(filter.pointPixelScale, 1))
        var w = Int((window.frame.width * scale).rounded())
        var h = Int((window.frame.height * scale).rounded())
        if w > o.maxWidth || h > o.maxHeight {
            let s = min(Double(o.maxWidth) / Double(w), Double(o.maxHeight) / Double(h))
            w = Int((Double(w) * s).rounded())
            h = Int((Double(h) * s).rounded())
        }
        w -= w % 2
        h -= h % 2
        guard w >= 64, h >= 64 else { throw PickError.tooSmall }

        let sink: FrameSink
        if let socketPath = o.socketPath {
            sink = try SocketSink(path: socketPath, session: o.session, account: o.account, width: w, height: h)
        } else {
            let path = o.outPath ?? (NSTemporaryDirectory() + "appcast-capture.h264")
            sink = try FileSink(url: URL(fileURLWithPath: path))
        }

        let latLock = NSLock()
        var latencies: [Double] = []
        let encoder = Encoder(
            width: w, height: h, fps: o.fps, bitrate: o.bitrate,
            onData: { data, key, ptsUs in sink.write(payload: data, key: key, ptsUs: ptsUs) },
            onLatency: { ms in
                latLock.lock()
                latencies.append(ms)
                latLock.unlock()
            }
        )
        try encoder.start()

        let runner = CaptureRunner(encoder: encoder, forceKey: { sink.takeForceKey() })
        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(o.fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        config.scalesToFit = true
        config.preservesAspectRatio = true

        let stream = SCStream(filter: filter, configuration: config, delegate: runner)
        try stream.addStreamOutput(runner, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "appcast.capture", qos: .userInteractive))

        print("采集 \(app?.applicationName ?? "?") [\(app?.bundleIdentifier ?? "-")] pid=\(app?.processID ?? 0) "
              + "win=\(window.windowID) \(String(format: "%.0f×%.0f pt", window.frame.width, window.frame.height)) "
              + "→ \(w)×\(h) px @\(o.fps)fps")

        let startedAt = Date()
        let statsTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "appcast.stats"))
        statsTimer.schedule(deadline: .now() + 1, repeating: 1)
        statsTimer.setEventHandler {
            latLock.lock()
            let sorted = latencies.suffix(300).sorted()
            latLock.unlock()
            func percentile(_ q: Double) -> Double {
                guard !sorted.isEmpty else { return 0 }
                let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
                return (sorted[i] * 100).rounded() / 100
            }
            let payload: [String: Any] = [
                "v": 0, "kind": "stats",
                "app": app?.applicationName ?? "",
                "title": window.title ?? "",
                "pid": Int(app?.processID ?? 0),
                "windowId": Int(window.windowID),
                "width": w, "height": h,
                "framesIn": runner.framesIn,
                "framesOut": sink.frames,
                "keyframes": sink.keyframes,
                "encodeP50": percentile(0.5),
                "encodeP95": percentile(0.95),
                "uptime": Int(Date().timeIntervalSince(startedAt)),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                sink.writeStats(text)
            }
        }
        statsTimer.resume()

        var usage0 = rusage()
        getrusage(RUSAGE_SELF, &usage0)
        let t0 = CFAbsoluteTimeGetCurrent()

        try await stream.startCapture()
        try await Task.sleep(nanoseconds: UInt64(o.seconds * 1_000_000_000))
        try? await stream.stopCapture()

        statsTimer.cancel()
        encoder.finish()
        sink.close()

        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        var usage1 = rusage()
        getrusage(RUSAGE_SELF, &usage1)
        let cpu = Double(usage1.ru_utime.tv_sec - usage0.ru_utime.tv_sec)
                + Double(usage1.ru_stime.tv_sec - usage0.ru_stime.tv_sec)
                + Double(usage1.ru_utime.tv_usec - usage0.ru_utime.tv_usec) / 1e6
                + Double(usage1.ru_stime.tv_usec - usage0.ru_stime.tv_usec) / 1e6

        let summary = Summary(
            window: .init(
                app: app?.applicationName ?? "?",
                bundleID: app?.bundleIdentifier ?? "-",
                pid: app?.processID ?? 0,
                windowID: Int(window.windowID),
                title: window.title ?? "",
                framePt: [window.frame.width, window.frame.height],
                capturePx: [w, h]
            ),
            seconds: (elapsed * 100).rounded() / 100,
            requestedFps: o.fps,
            framesIn: runner.framesIn,
            framesOut: sink.frames,
            keyframes: sink.keyframes,
            fpsIn: (Double(runner.framesIn) / elapsed * 10).rounded() / 10,
            fpsOut: (Double(sink.frames) / elapsed * 10).rounded() / 10,
            encodeMsP50: percentile(latencies, 0.5),
            encodeMsP95: percentile(latencies, 0.95),
            cpuPercent: (cpu / elapsed * 100 * 10).rounded() / 10,
            bytes: sink.bytes,
            output: sink.destination
        )

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = String(data: try enc.encode(summary), encoding: .utf8) ?? "{}"
        print(json)
        if let p = o.metricsPath {
            try? json.write(toFile: p, atomically: true, encoding: .utf8)
        }
    }
}
