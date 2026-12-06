import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import ScreenCaptureKit

public struct CaptureConfig {
    public var query = WindowQuery()
    public var fps = 30
    public var maxWidth = 1920
    public var maxHeight = 1200
    public var bitrate = 8_000_000
    /// 档位名。只记在 stats 里给人看，不影响采集参数（采集参数由宿主按档位算好后填）。
    public var profile = "sharp"
    public var socketPath: String?
    public var outPath: String?
    public var session = "s1"
    public var account = ""
    /// 有 CDP 地址时，用页面视口算出浏览器 chrome 的高度，只采内容区。
    public var cdpURL: URL?
    public var contentOnly = true

    public init() {}
}

public struct CaptureSnapshot {
    public var app = ""
    public var title = ""
    public var pid: Int32 = 0
    public var windowID = 0
    public var width = 0
    public var height = 0
    public var framesIn = 0
    public var framesOut = 0
    public var keyframes = 0
    public var encodeP50 = 0.0
    public var encodeP95 = 0.0
    /// 裁掉的顶部 chrome，单位 point；0 表示整窗采集。
    public var chromePt = 0
    public var started = Date()

    public var uptime: Int { Int(Date().timeIntervalSince(started)) }
    public var fps: Double {
        let s = Double(uptime)
        return s > 0 ? (Double(framesIn) / s * 10).rounded() / 10 : 0
    }
}

public enum CaptureError: Error, CustomStringConvertible {
    case noPermission
    case noSink

    public var description: String {
        switch self {
        case .noPermission: return "Screen recording permission not granted"
        case .noSink: return "No output configured (socket or file)"
        }
    }
}

/// 一路采集：选窗口 → 裁剪内容区 → SCStream → H.264 → sink。
public final class CaptureEngine {
    private let config: CaptureConfig
    private var stream: SCStream?
    private var runner: CaptureRunner?
    private var encoder: Encoder?
    private var sink: FrameSink?
    private var statsTimer: DispatchSourceTimer?
    private let latLock = NSLock()
    private var latencies: [Double] = []
    private let stopLock = NSLock()
    private var stopped = false
    private var startDate = Date()
    private var chromePt: CGFloat = 0

    public private(set) var snapshot = CaptureSnapshot()
    public var onSnapshot: ((CaptureSnapshot) -> Void)?
    public var onLog: ((String) -> Void)?
    /// 采集流被系统停掉时（窗口关闭、分辨率切换等）回调，交给上层决定重启。
    public var onStreamStop: ((String) -> Void)?

    public init(config: CaptureConfig) {
        self.config = config
    }

    public func start() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw CaptureError.noPermission
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let window = try pickWindow(content, config.query)
        let app = window.owningApplication
        let frame = window.frame

        // 只采页面内容区：顶部 chrome 的高度 = 窗口高 - 视口高（都用 point）。
        var chrome: CGFloat = 0
        if config.contentOnly, let cdp = config.cdpURL {
            do {
                let vp = try await fetchViewport(cdp: cdp)
                let scale = frame.width / CGFloat(vp.cssWidth)
                let contentH = CGFloat(vp.cssHeight) * scale
                let c = frame.height - contentH
                if c > 0 && c < frame.height - 64 {
                    chrome = c
                }
            } catch {
                report("Content crop unavailable; capturing the whole window: \(error)")
            }
        }
        chromePt = chrome
        let rect = CGRect(x: 0, y: chrome, width: frame.width, height: frame.height - chrome)

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let pixelScale = CGFloat(max(filter.pointPixelScale, 1))
        var w = Int((rect.width * pixelScale).rounded())
        var h = Int((rect.height * pixelScale).rounded())
        if w > config.maxWidth || h > config.maxHeight {
            let s = min(Double(config.maxWidth) / Double(w), Double(config.maxHeight) / Double(h))
            w = Int((Double(w) * s).rounded())
            h = Int((Double(h) * s).rounded())
        }
        w -= w % 2
        h -= h % 2
        guard w >= 64, h >= 64 else { throw PickError.tooSmall }

        let sink: FrameSink
        if let socketPath = config.socketPath {
            sink = try SocketSink(path: socketPath, session: config.session,
                                  account: config.account, width: w, height: h)
        } else {
            let path = config.outPath ?? (NSTemporaryDirectory() + "egolite-capture.h264")
            sink = try FileSink(url: URL(fileURLWithPath: path))
        }
        self.sink = sink
        (sink as? SocketSink)?.onBroken = { [weak self] in
            self?.onStreamStop?("relay 连接断开")
        }

        let encoder = Encoder(
            width: w, height: h, fps: config.fps, bitrate: config.bitrate,
            onData: { data, key, ptsUs in sink.write(payload: data, key: key, ptsUs: ptsUs) },
            onLatency: { [weak self] ms in
                guard let self else { return }
                self.latLock.lock()
                self.latencies.append(ms)
                if self.latencies.count > 600 { self.latencies.removeFirst(300) }
                self.latLock.unlock()
            }
        )
        try encoder.start()
        self.encoder = encoder

        let runner = CaptureRunner(encoder: encoder, forceKey: { sink.takeForceKey() },
                                   bitrate: { (sink as? SocketSink)?.takeBitrate() })
        runner.onStreamStop = { [weak self] msg in self?.onStreamStop?(msg) }
        self.runner = runner

        let sc = SCStreamConfiguration()
        sc.width = w
        sc.height = h
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        sc.pixelFormat = kCVPixelFormatType_32BGRA
        sc.queueDepth = 3
        sc.showsCursor = false
        sc.capturesAudio = false
        sc.preservesAspectRatio = true
        if chrome > 0 {
            sc.sourceRect = rect
            sc.scalesToFit = true
        }

        let stream = SCStream(filter: filter, configuration: sc, delegate: runner)
        try stream.addStreamOutput(runner, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "egolite.capture", qos: .userInteractive))
        self.stream = stream

        snapshot = CaptureSnapshot()
        snapshot.app = app?.applicationName ?? ""
        snapshot.title = window.title ?? ""
        snapshot.pid = app?.processID ?? 0
        snapshot.windowID = Int(window.windowID)
        snapshot.width = w
        snapshot.height = h
        snapshot.chromePt = Int(chrome.rounded())
        snapshot.started = Date()
        startDate = Date()

        report("Capturing \(snapshot.app) pid=\(snapshot.pid) win=\(snapshot.windowID) "
               + "\(Int(frame.width))×\(Int(frame.height))pt"
               + (chrome > 0 ? ", cropped \(Int(chrome))pt of chrome" : "")
               + " → \(w)×\(h)px @\(config.fps)fps")

        startStatsTimer()

        try await stream.startCapture()
    }

    public func stop() async {
        // 可能被 loop 和 SessionRunner.stop 同时调用；SCStream 只能 stop 一次，
        // 重复 stop 会触发 libdispatch 的 "Resurrection of an object" 崩溃。
        stopLock.lock()
        if stopped {
            stopLock.unlock()
            return
        }
        stopped = true
        let streamToStop = stream
        let timerToCancel = statsTimer
        stream = nil
        statsTimer = nil
        stopLock.unlock()

        timerToCancel?.cancel()
        if let streamToStop {
            try? await streamToStop.stopCapture()
        }
        encoder?.finish()
        sink?.close()
        encoder = nil
        sink = nil
        runner = nil
    }

    /// 采集出来的浏览器 chrome 高度（point）。测试和诊断用。
    public var chromeHeight: Int { Int(chromePt.rounded()) }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "egolite.stats"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.emitStats() }
        timer.resume()
        statsTimer = timer
    }

    private func emitStats() {
        guard let runner, let sink else { return }
        latLock.lock()
        let sorted = latencies.suffix(300).sorted()
        latLock.unlock()
        func percentile(_ q: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
            return (sorted[i] * 100).rounded() / 100
        }

        snapshot.framesIn = runner.framesIn
        snapshot.framesOut = sink.frames
        snapshot.keyframes = sink.keyframes
        snapshot.encodeP50 = percentile(0.5)
        snapshot.encodeP95 = percentile(0.95)

        let payload: [String: Any] = [
            "v": 0, "kind": "stats",
            "app": snapshot.app,
            "title": snapshot.title,
            "pid": Int(snapshot.pid),
            "windowId": snapshot.windowID,
            "width": snapshot.width, "height": snapshot.height,
            "framesIn": snapshot.framesIn,
            "framesOut": snapshot.framesOut,
            "keyframes": snapshot.keyframes,
            "encodeP50": snapshot.encodeP50,
            "encodeP95": snapshot.encodeP95,
            "uptime": snapshot.uptime,
            "chromePt": snapshot.chromePt,
            "profile": config.profile,
            "bitrate": config.bitrate,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            sink.writeStats(text)
        }
        onSnapshot?(snapshot)
    }

    private func report(_ line: String) {
        onLog?(line)
        logStderr(line)
    }
}
