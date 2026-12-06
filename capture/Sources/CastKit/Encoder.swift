import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

enum EncoderError: Error, CustomStringConvertible {
    case create(OSStatus)
    var description: String {
        switch self {
        case .create(let s): return "Cannot create H.264 encoder (\(s))"
        }
    }
}

private let encoderCallback: VTCompressionOutputCallback = { refcon, _, status, flags, sampleBuffer in
    guard status == noErr, let refcon, let sampleBuffer else { return }
    let encoder = Unmanaged<Encoder>.fromOpaque(refcon).takeUnretainedValue()
    encoder.receive(status: status, flags: flags, sampleBuffer: sampleBuffer)
}

/// VideoToolbox 硬件 H.264。输出 Annex B，每个关键帧前重贴 SPS/PPS。
final class Encoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private let onData: (Data, Bool, Int64) -> Void
    private let onLatency: (Double) -> Void

    private let lock = NSLock()
    private var submitted: [Int64: CFAbsoluteTime] = [:]

    init(width: Int, height: Int, fps: Int, bitrate: Int,
         onData: @escaping (Data, Bool, Int64) -> Void,
         onLatency: @escaping (Double) -> Void) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.onData = onData
        self.onLatency = onLatency
    }

    private let fps: Int
    private var bitrate: Int

    /// 运行时降/升码率：relay 根据观众端 RTCP 的丢包情况会来调。
    func setBitrate(_ bps: Int) {
        let clamped = max(500_000, min(12_000_000, bps))
        lock.lock()
        let changed = clamped != bitrate
        bitrate = clamped
        let s = session
        lock.unlock()
        guard changed, let s else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: clamped as CFTypeRef)
    }

    func start() throws {
        var s: VTCompressionSession?
        let hardware: [String: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
        ]
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: hardware as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encoderCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &s
        )
        if status != noErr {
            // 硬件编码不可用时退回系统默认，并在遥测里能看出来。
            FileHandle.standardError.write(Data("Hardware encoder unavailable (\(status)); falling back to default\n".utf8))
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: encoderCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &s
            )
        }
        guard status == noErr, let s else { throw EncoderError.create(status) }
        session = s

        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        // 周期性关键帧放宽到 5 秒：每次关键帧都是一大坨数据，链路上更容易被打爆。
        // 远端丢参考帧时浏览器会发 PLI，relay 会转成 force-key。
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, fps * 5)
    }

    private func set(_ key: CFString, _ value: Any) {
        guard let session else { return }
        let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        if status != noErr {
            FileHandle.standardError.write(Data("Failed to set encoder property \(key): \(status)\n".utf8))
        }
    }

    func encode(_ buffer: CVPixelBuffer, pts: CMTime, forceKey: Bool) {
        guard let session else { return }
        lock.lock()
        submitted[pts.value] = CFAbsoluteTimeGetCurrent()
        if submitted.count > 240 { submitted.removeAll() }
        lock.unlock()

        var props: CFDictionary?
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer,
            presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        if status != noErr {
            FileHandle.standardError.write(Data("Failed to encode frame: \(status)\n".utf8))
        }
    }

    func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    fileprivate func receive(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer) {
        if flags.contains(.frameDropped) { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        lock.lock()
        let t0 = submitted.removeValue(forKey: pts.value)
        lock.unlock()
        if let t0 {
            onLatency((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }

        guard let data = Encoder.annexB(sampleBuffer) else { return }
        let seconds = CMTimeGetSeconds(pts)
        let ptsUs = seconds.isFinite ? Int64((seconds * 1_000_000).rounded()) : 0
        onData(data, Encoder.isKeyframe(sampleBuffer), ptsUs)
    }

    // MARK: - Annex B

    fileprivate static func isKeyframe(_ sb: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[String: Any]],
              let first = arr.first else { return false }
        let notSync = first[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
        return !notSync
    }

    fileprivate static func annexB(_ sb: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var total = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &total, dataPointerOut: nil) == noErr,
              total > 0 else { return nil }

        var raw = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &raw) == noErr else {
            return nil
        }

        var out = Data()
        var nalLengthSize = 4
        var key = false

        if let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            var lenSize: Int32 = 4
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lenSize
            )
            nalLengthSize = Int(lenSize)
            key = isKeyframe(sb)

            if key {
                for i in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, size > 0 {
                        out.append(contentsOf: [0, 0, 0, 1])
                        out.append(ptr, count: size)
                    }
                }
            }
        }

        var offset = 0
        while offset + nalLengthSize <= total {
            var len = 0
            for i in 0..<nalLengthSize { len = (len << 8) | Int(raw[offset + i]) }
            offset += nalLengthSize
            guard len > 0, offset + len <= total else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(contentsOf: raw[offset..<(offset + len)])
            offset += len
        }
        return out.isEmpty ? nil : out
    }
}
