import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import CastKit

struct Summary: Encodable {
    struct WindowInfo: Encodable {
        let app: String
        let bundleID: String
        let pid: Int32
        let windowID: Int
        let title: String
        let framePt: [Double]
        let capturePx: [Int]
        let chromePt: Int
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
    let output: String
}

@main
struct CastKitCLI {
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
        if o.list {
            guard CGPreflightScreenCaptureAccess() else {
                FileHandle.standardError.write(Data("没有屏幕录制权限，--list 也需要它\n".utf8))
                _ = CGRequestScreenCaptureAccess()
                exit(2)
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            listWindows(content)
            return
        }

        var config = CaptureConfig()
        config.query = WindowQuery(pid: o.pid, bundleID: o.bundleID, title: o.title)
        config.fps = o.fps
        config.maxWidth = o.maxWidth
        config.maxHeight = o.maxHeight
        config.bitrate = o.bitrate
        config.socketPath = o.socketPath
        config.outPath = o.outPath
        config.session = o.session
        config.account = o.account
        config.cdpURL = o.cdpURL
        config.contentOnly = o.cdpURL != nil && !o.fullWindow

        let engine = CaptureEngine(config: config)
        let t0 = CFAbsoluteTimeGetCurrent()
        try await engine.start()
        print("开始采集，\(o.seconds) 秒…")
        try await Task.sleep(nanoseconds: UInt64(o.seconds * 1_000_000_000))
        await engine.stop()

        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        let s = engine.snapshot
        let summary = Summary(
            window: .init(
                app: s.app,
                bundleID: "-",
                pid: s.pid,
                windowID: s.windowID,
                title: s.title,
                framePt: [],
                capturePx: [s.width, s.height],
                chromePt: s.chromePt
            ),
            seconds: (elapsed * 100).rounded() / 100,
            requestedFps: o.fps,
            framesIn: s.framesIn,
            framesOut: s.framesOut,
            keyframes: s.keyframes,
            fpsIn: (Double(s.framesIn) / elapsed * 10).rounded() / 10,
            fpsOut: (Double(s.framesOut) / elapsed * 10).rounded() / 10,
            encodeMsP50: s.encodeP50,
            encodeMsP95: s.encodeP95,
            output: o.socketPath.map { "unix:\($0)" } ?? (o.outPath ?? "(临时文件)")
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
