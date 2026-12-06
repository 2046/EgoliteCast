import Foundation
import Darwin
import CoreMedia
import ScreenCaptureKit

protocol FrameSink: AnyObject {
    var destination: String { get }
    var frames: Int { get }
    var keyframes: Int { get }
    var bytes: Int { get }
    func write(payload: Data, key: Bool, ptsUs: Int64)
    func takeForceKey() -> Bool
    func writeStats(_ json: String)
    func close()
}

/// 写 Annex B 到文件。关键帧前已经由 Encoder 贴好 SPS/PPS。
final class FileSink: FrameSink {
    private let url: URL
    private let handle: FileHandle
    private let lock = NSLock()
    private(set) var bytes = 0
    private(set) var frames = 0
    private(set) var keyframes = 0

    var destination: String { url.path }

    init(url: URL) throws {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func write(payload: Data, key: Bool, ptsUs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        handle.write(payload)
        bytes += payload.count
        frames += 1
        if key { keyframes += 1 }
    }

    func takeForceKey() -> Bool { false }

    func writeStats(_ json: String) {}

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.close()
    }
}

/// 写帧到 relay 的 Unix socket。
///
/// 封装：u32 总长 | u32 头长 | JSON 头 | H.264 Annex B
final class SocketSink: FrameSink {
    private let path: String
    private let width: Int
    private let height: Int
    private let fd: Int32
    private let lock = NSLock()
    private var seq: Int64 = 0
    private var forceKeyPending = false
    private var bitratePending: Int?
    private var broken = false
    /// relay 重启或断开时回调，让上层重建整条采集。
    var onBroken: (() -> Void)?
    private(set) var bytes = 0
    private(set) var frames = 0
    private(set) var keyframes = 0

    var destination: String { "unix:\(path)" }

    init(path: String, session: String, account: String, width: Int, height: Int) throws {
        self.path = path
        self.width = width
        self.height = height

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.make(errno) }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            throw SocketError.pathTooLong
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[pathBytes.count] = 0
            }
        }

        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard result == 0 else {
            let saved = errno
            Darwin.close(fd)
            throw SocketError.connect(saved, path)
        }
        self.fd = fd

        // 第一帧是 hello：relay 靠它认出这是哪个会话。
        let accountField = account.isEmpty ? "" : ",\"account\":\"\(account)\""
        let hello = "{\"v\":0,\"kind\":\"hello\",\"session\":\"\(session)\"\(accountField)}"
            .data(using: .utf8)!
        writeFrame(header: hello, payload: Data())

        // relay 会在新观众加入时要求立刻出一个关键帧。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.readControlLoop()
        }
    }

    func writeStats(_ json: String) {
        guard let data = json.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        writeFrame(header: data, payload: Data())
    }

    func takeForceKey() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let pending = forceKeyPending
        forceKeyPending = false
        return pending
    }

    /// relay 下发的目标码率；没有新值就返回 nil。
    func takeBitrate() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let pending = bitratePending
        bitratePending = nil
        return pending
    }

    private func readControlLoop() {
        var head = [UInt8](repeating: 0, count: 8)
        while true {
            let ok = head.withUnsafeMutableBytes { ptr -> Bool in
                readExact(ptr.baseAddress!, 8)
            }
            guard ok else { return }

            let total = Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
            let headLen = Int(head[4]) << 24 | Int(head[5]) << 16 | Int(head[6]) << 8 | Int(head[7])
            guard total >= 0, headLen > 0, headLen <= total, total < 1 << 20 else { return }

            var raw = [UInt8](repeating: 0, count: total)
            let readOK = raw.withUnsafeMutableBytes { ptr -> Bool in
                readExact(ptr.baseAddress!, total)
            }
            guard readOK else { return }

            let header = String(bytes: raw[0..<headLen], encoding: .utf8) ?? ""
            let obj = header.data(using: .utf8).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            switch obj?["kind"] as? String {
            case "force-key":
                lock.lock()
                forceKeyPending = true
                lock.unlock()
            case "set-bitrate":
                if let bps = obj?["bps"] as? Int {
                    lock.lock()
                    bitratePending = bps
                    lock.unlock()
                }
            default:
                // 兼容旧格式：只看字符串
                if header.contains("force-key") {
                    lock.lock()
                    forceKeyPending = true
                    lock.unlock()
                }
            }
        }
    }

    private func readExact(_ buf: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, buf.advanced(by: offset), count - offset)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }

    private func writeFrame(header: Data, payload: Data) {
        var total = UInt32(header.count + payload.count).bigEndian
        var headLen = UInt32(header.count).bigEndian
        var out = Data(bytes: &total, count: 4)
        out.append(Data(bytes: &headLen, count: 4))
        out.append(header)
        out.append(payload)

        _ = out.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    func write(payload: Data, key: Bool, ptsUs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }

        seq += 1
        let header = "{\"v\":0,\"seq\":\(seq),\"ptsUs\":\(ptsUs),\"key\":\(key),\"codec\":\"h264\",\"w\":\(width),\"h\":\(height)}"
            .data(using: .utf8)!

        var total = UInt32(header.count + payload.count).bigEndian
        var headLen = UInt32(header.count).bigEndian
        var out = Data(bytes: &total, count: 4)
        out.append(Data(bytes: &headLen, count: 4))
        out.append(header)
        out.append(payload)

        let ok = out.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }

        if ok {
            bytes += out.count
            frames += 1
            if key { keyframes += 1 }
        } else {
            reportBroken()
        }
    }

    private func reportBroken() {
        guard !broken else { return }
        broken = true
        onBroken?()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        _ = Darwin.close(fd)
    }
}

enum SocketError: Error, CustomStringConvertible {
    case make(Int32)
    case connect(Int32, String)
    case pathTooLong

    var description: String {
        switch self {
        case .make(let e): return "Cannot create socket: \(String(cString: strerror(e)))"
        case .connect(let e, let p): return "Cannot connect to relay (\(p)): \(String(cString: strerror(e)))"
        case .pathTooLong: return "socket path is too long"
        }
    }
}

final class CaptureRunner: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let encoder: Encoder
    private let forceKey: () -> Bool
    private let bitrate: () -> Int?
    private(set) var framesIn = 0
    private var firstPTS: CMTime?
    var onStreamStop: ((String) -> Void)?

    init(encoder: Encoder, forceKey: @escaping () -> Bool, bitrate: @escaping () -> Int?) {
        self.encoder = encoder
        self.forceKey = forceKey
        self.bitrate = bitrate
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard outputType == .screen, sampleBuffer.isValid else { return }

        // idle / blank 帧不送编码器：SCK 在画面静止时会重复标记，送进去只会浪费码流。
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = arr.first?[SCStreamFrameInfo.status] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if firstPTS == nil { firstPTS = pts }
        framesIn += 1
        if let bps = bitrate() { encoder.setBitrate(bps) }
        encoder.encode(pixelBuffer, pts: pts, forceKey: framesIn == 1 || forceKey())
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write(Data("Capture stream stopped: \(error.localizedDescription)\n".utf8))
        onStreamStop?(error.localizedDescription)
    }
}
