import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One real-time H.264 video sample formatted as an Annex-B byte stream (`00 00 00 01` start codes),
/// ready for WebRTC/RTP packetization or local transport adapters without bundling third-party binaries.
struct EncodedH264Sample: Sendable {
    let sequence: UInt64
    let presentationTimestampMs: Int64
    let isKeyFrame: Bool
    let annexB: Data
    let encodeDurationUs: Int
}

/// Bounded telemetry snapshot for `ScreenVideoEncoder`.
struct ScreenEncoderStats: Equatable, Sendable {
    var framesSubmitted: Int = 0
    var framesEncoded: Int = 0
    var framesDroppedBackpressure: Int = 0
    var encodeErrors: Int = 0
    var totalBytes: Int = 0
    var keyFrames: Int = 0
    var hardwareAccelerated: Bool = false
    var lastEncodeUs: Int = 0
}

/// Clean-room transport boundary so an open-source WebRTC/LiveKit adapter can consume
/// `ScreenVideoEncoder` output directly without modifying capture or encoding logic.
protocol LiveVideoTransport: AnyObject, Sendable {
    var isReady: Bool { get }
    func sendAnnexBFrame(_ sample: EncodedH264Sample)
    func sendRTPPayload(_ payload: Data, timestamp90kHz: UInt32, marker: Bool)
}

/// Pure RFC 6184 H.264 RTP NAL packetizer (Single-NAL + FU-A fragmentation for MTU <= 1200 B).
enum H264RTPNALPacketizer {
    struct Packet: Equatable, Sendable {
        let payload: Data
        let marker: Bool
        let isFragmented: Bool
    }

    static func splitAnnexBNALs(_ annexB: Data) -> [Data] {
        let bytes = [UInt8](annexB)
        var starts: [(start: Int, payloadStart: Int)] = []
        var i = 0
        while i + 3 <= bytes.count {
            if i + 4 <= bytes.count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                starts.append((i, i + 4))
                i += 4
                continue
            }
            if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                starts.append((i, i + 3))
                i += 3
                continue
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var nals: [Data] = []
        nals.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let pStart = starts[idx].payloadStart
            let pEnd = (idx + 1 < starts.count) ? starts[idx + 1].start : bytes.count
            if pEnd > pStart {
                nals.append(Data(bytes[pStart..<pEnd]))
            }
        }
        return nals
    }

    static func packetize(annexB: Data, maxPayloadBytes: Int = 1180) -> [Packet] {
        let mtu = max(16, maxPayloadBytes)
        let nals = splitAnnexBNALs(annexB)
        var packets: [Packet] = []
        for (nalIdx, nal) in nals.enumerated() {
            let isLastNAL = (nalIdx == nals.count - 1)
            if nal.count <= mtu {
                packets.append(Packet(payload: nal, marker: isLastNAL, isFragmented: false))
                continue
            }
            let nalHeader = nal[nal.startIndex]
            let nriAndF = nalHeader & 0xE0
            let nalType = nalHeader & 0x1F
            let fuIndicator = nriAndF | 28 // RFC 6184 FU-A
            let body = nal[(nal.startIndex + 1)...]
            let chunkSize = mtu - 2
            var offset = body.startIndex
            while offset < body.endIndex {
                let end = body.index(offset, offsetBy: min(chunkSize, body.distance(from: offset, to: body.endIndex)))
                let isStart = (offset == body.startIndex)
                let isEnd = (end == body.endIndex)
                let fuHeader = (isStart ? 0x80 : 0x00) | (isEnd ? 0x40 : 0x00) | nalType
                var payload = Data(capacity: 2 + body.distance(from: offset, to: end))
                payload.append(fuIndicator)
                payload.append(fuHeader)
                payload.append(body[offset..<end])
                packets.append(Packet(payload: payload, marker: isLastNAL && isEnd, isFragmented: true))
                offset = end
            }
        }
        return packets
    }

    /// Reassemble packets back into raw NAL units (used for deterministic round-trip verification).
    static func reassemble(_ packets: [Packet]) -> [Data] {
        var out: [Data] = []
        var currentFU = Data()
        for pkt in packets {
            guard !pkt.payload.isEmpty else { continue }
            let b0 = pkt.payload[pkt.payload.startIndex]
            if (b0 & 0x1F) == 28, pkt.payload.count >= 2 {
                let fuHeader = pkt.payload[pkt.payload.startIndex + 1]
                let isStart = (fuHeader & 0x80) != 0
                let isEnd = (fuHeader & 0x40) != 0
                let nalType = fuHeader & 0x1F
                if isStart {
                    currentFU = Data([(b0 & 0xE0) | nalType])
                }
                if pkt.payload.count > 2 {
                    currentFU.append(pkt.payload[(pkt.payload.startIndex + 2)...])
                }
                if isEnd && !currentFU.isEmpty {
                    out.append(currentFU)
                    currentFU = Data()
                }
            } else {
                out.append(pkt.payload)
            }
        }
        return out
    }
}

/// Pure, deterministically testable AVCC-to-Annex-B H.264 NAL packetizer using standard CoreMedia APIs.
enum H264AnnexBPacketizer {
    static let startCode = Data([0x00, 0x00, 0x00, 0x01])

    static func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }

    static func extractParameterSets(from formatDesc: CMFormatDescription) -> (sets: [Data], nalLengthSize: Int) {
        var count = 0
        var nalHeaderLen: Int32 = 4
        let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &nalHeaderLen
        )
        guard countStatus == noErr, count > 0 else {
            return ([], max(1, min(4, Int(nalHeaderLen))))
        }
        var sets: [Data] = []
        sets.reserveCapacity(count)
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: i,
                parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            if status == noErr, let ptr, size > 0 {
                sets.append(Data(bytes: ptr, count: size))
            }
        }
        return (sets, max(1, min(4, Int(nalHeaderLen))))
    }

    /// Convert length-prefixed AVCC H.264 NAL units into an Annex-B byte stream.
    /// Rejects invalid `nalLengthSize` values and truncated/overflowing unit lengths.
    static func avccToAnnexB(
        data: Data,
        nalLengthSize: Int = 4,
        parameterSets: [Data] = [],
        prependParameterSets: Bool = false
    ) -> Data? {
        guard (1...4).contains(nalLengthSize) else { return nil }
        var out = Data()
        if prependParameterSets {
            for ps in parameterSets where !ps.isEmpty {
                out.append(startCode)
                out.append(ps)
            }
        }
        var offset = 0
        let total = data.count
        var nalCount = 0
        while offset < total {
            guard offset + nalLengthSize <= total else { return nil }
            var nalLen = 0
            for i in 0..<nalLengthSize {
                nalLen = (nalLen << 8) | Int(data[data.startIndex + offset + i])
            }
            offset += nalLengthSize
            guard nalLen > 0, offset + nalLen <= total else { return nil }
            out.append(startCode)
            let start = data.startIndex + offset
            out.append(data[start..<(start + nalLen)])
            offset += nalLen
            nalCount += 1
        }
        guard nalCount > 0 else { return nil }
        return out
    }

    static func packetize(sampleBuffer: CMSampleBuffer, sequence: UInt64, ptsMs: Int64, encodeDurationUs: Int) -> EncodedH264Sample? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else { return nil }
        let rawData = Data(bytes: dataPointer, count: totalLength)
        let key = isKeyFrame(sampleBuffer)
        let paramInfo: (sets: [Data], nalLengthSize: Int)
        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            paramInfo = extractParameterSets(from: fmt)
        } else {
            paramInfo = ([], 4)
        }
        guard let annexB = avccToAnnexB(
            data: rawData,
            nalLengthSize: paramInfo.nalLengthSize,
            parameterSets: paramInfo.sets,
            prependParameterSets: key
        ) else {
            return nil
        }
        return EncodedH264Sample(
            sequence: sequence,
            presentationTimestampMs: ptsMs,
            isKeyFrame: key,
            annexB: annexB,
            encodeDurationUs: max(0, encodeDurationUs)
        )
    }

    /// Wrap a `CGImage` into a `32BGRA` `CVPixelBuffer` suitable for `VTCompressionSession`.
    static func makePixelBuffer(from image: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard width >= 16, height >= 16 else { return nil }
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}

/// Clean-room real-time VideoToolbox H.264 encoder with bounded in-flight backpressure and Annex-B output.
/// Prefers hardware acceleration on Apple Silicon and falls back to VideoToolbox software encoding when unavailable.
final class ScreenVideoEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private let maxInFlight: Int
    private var session: VTCompressionSession?
    private var configuredWidth: Int32 = 0
    private var configuredHeight: Int32 = 0
    private var inFlight = 0
    private var nextSeq: UInt64 = 0
    private var stats = ScreenEncoderStats()

    init(maxInFlight: Int = 2) {
        self.maxInFlight = max(1, min(6, maxInFlight))
    }

    deinit {
        invalidate()
    }

    var currentStats: ScreenEncoderStats {
        lock.withLock { stats }
    }

    func configure(
        width: Int32,
        height: Int32,
        fps: Int32 = 15,
        bitrate: Int = 2_000_000,
        keyFrameInterval: Int = 30
    ) throws {
        // H.264 encoders require even dimensions >= 16.
        let evenW = max(16, (width + 1) & ~1)
        let evenH = max(16, (height + 1) & ~1)
        let existing = lock.withLock { (session, configuredWidth, configuredHeight) }
        if existing.0 != nil && existing.1 == evenW && existing.2 == evenH {
            return
        }
        invalidate()

        var created: VTCompressionSession?
        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: evenW,
            height: evenH,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let vtSession = created else {
            throw ModelFailure(description: "VideoToolbox H.264 encoder unavailable (OSStatus \(status)).")
        }

        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: max(1, min(60, fps))))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: max(128_000, bitrate)))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(1, keyFrameInterval)))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)

        var rawProp: UnsafeMutableRawPointer? = nil
        let copyStatus = withUnsafeMutablePointer(to: &rawProp) { ptr in
            VTSessionCopyProperty(
                vtSession,
                key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault,
                valueOut: ptr
            )
        }
        let isHW: Bool
        if copyStatus == noErr, let rawProp {
            let cfObj = Unmanaged<CFTypeRef>.fromOpaque(rawProp).takeRetainedValue()
            isHW = (cfObj as? NSNumber)?.boolValue ?? false
        } else {
            isHW = false
        }

        let prepStatus = VTCompressionSessionPrepareToEncodeFrames(vtSession)
        guard prepStatus == noErr else {
            VTCompressionSessionInvalidate(vtSession)
            throw ModelFailure(description: "VideoToolbox H.264 prepare failed (OSStatus \(prepStatus)).")
        }

        lock.withLock {
            session = vtSession
            configuredWidth = evenW
            configuredHeight = evenH
            inFlight = 0
            stats.hardwareAccelerated = isHW
        }
    }

    @discardableResult
    func encode(
        pixelBuffer: CVPixelBuffer,
        ptsMs: Int64,
        forceKeyFrame: Bool = false,
        onSample: @escaping @Sendable (EncodedH264Sample) -> Void
    ) -> Bool {
        let state: (VTCompressionSession, UInt64)? = lock.withLock {
            guard let s = session else { return nil }
            stats.framesSubmitted += 1
            guard inFlight < maxInFlight else {
                stats.framesDroppedBackpressure += 1
                return nil
            }
            inFlight += 1
            nextSeq &+= 1
            return (s, nextSeq)
        }
        guard let (vtSession, seq) = state else { return false }

        let startedNs = DispatchTime.now().uptimeNanoseconds
        let pts = CMTime(value: ptsMs, timescale: 1000)
        var frameProps: CFDictionary?
        if forceKeyFrame {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }
        let status = VTCompressionSessionEncodeFrame(
            vtSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] cbStatus, _, sampleBuffer in
            let elapsedUs = Int(min(UInt64(Int.max), (DispatchTime.now().uptimeNanoseconds &- startedNs) / 1000))
            guard let self else { return }
            defer {
                self.lock.withLock { self.inFlight = max(0, self.inFlight - 1) }
            }
            guard cbStatus == noErr,
                  let sampleBuffer,
                  let encoded = H264AnnexBPacketizer.packetize(
                    sampleBuffer: sampleBuffer,
                    sequence: seq,
                    ptsMs: ptsMs,
                    encodeDurationUs: elapsedUs
                  ) else {
                self.lock.withLock { self.stats.encodeErrors += 1 }
                return
            }
            self.lock.withLock {
                self.stats.framesEncoded += 1
                self.stats.totalBytes += encoded.annexB.count
                if encoded.isKeyFrame { self.stats.keyFrames += 1 }
                self.stats.lastEncodeUs = elapsedUs
            }
            onSample(encoded)
        }
        if status != noErr {
            lock.withLock {
                inFlight = max(0, inFlight - 1)
                stats.encodeErrors += 1
            }
            return false
        }
        return true
    }

    @discardableResult
    func encode(
        image: CGImage,
        ptsMs: Int64,
        forceKeyFrame: Bool = false,
        onSample: @escaping @Sendable (EncodedH264Sample) -> Void
    ) -> Bool {
        let dims = lock.withLock { (configuredWidth, configuredHeight) }
        guard dims.0 >= 16, dims.1 >= 16,
              let pb = H264AnnexBPacketizer.makePixelBuffer(from: image, width: Int(dims.0), height: Int(dims.1)) else {
            lock.withLock { stats.encodeErrors += 1 }
            return false
        }
        return encode(pixelBuffer: pb, ptsMs: ptsMs, forceKeyFrame: forceKeyFrame, onSample: onSample)
    }

    func flush() {
        guard let vtSession = lock.withLock({ session }) else { return }
        VTCompressionSessionCompleteFrames(vtSession, untilPresentationTimeStamp: .invalid)
    }

    func invalidate() {
        let old = lock.withLock { () -> VTCompressionSession? in
            let s = session
            session = nil
            configuredWidth = 0
            configuredHeight = 0
            inFlight = 0
            return s
        }
        if let old {
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
    }
}
