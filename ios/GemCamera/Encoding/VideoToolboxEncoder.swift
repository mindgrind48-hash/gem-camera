import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

public struct EncodedVideoAccessUnit: Sendable {
    public let ptsMicroseconds: Int64
    public let durationMicroseconds: UInt32
    public let codec: WireVideoCodec
    public let width: Int
    public let height: Int
    public let fps: Double
    public let isKeyframe: Bool
    public let parameterSetsIncluded: Bool
    public let isDiscontinuity: Bool
    public let orientationDegrees: UInt16
    public let annexBData: Data
    public let parameterSetsBase64: [String]
}

public enum TimestampValidationOutcome: Equatable, Sendable {
    case accept(pts: CMTime)
    case resetSessionRequired(pts: CMTime)
    case dropInvalid
}

/// Ensures strictly monotonically increasing presentation timestamps as required by
/// Apple VideoToolbox (`VTCompressionSessionEncodeFrame`).
public struct EncoderTimestampTracker: Sendable {
    public private(set) var lastSubmittedPTS: CMTime = .invalid

    public init() {}

    public mutating func validate(pts: CMTime) -> TimestampValidationOutcome {
        guard pts.isValid, pts.isNumeric else {
            return .dropInvalid
        }
        if lastSubmittedPTS.isValid && CMTimeCompare(pts, lastSubmittedPTS) <= 0 {
            lastSubmittedPTS = pts
            return .resetSessionRequired(pts: pts)
        }
        lastSubmittedPTS = pts
        return .accept(pts: pts)
    }

    public mutating func reset() {
        lastSubmittedPTS = .invalid
    }
}

/// Hardware-accelerated low-latency VideoToolbox H.264 / HEVC encoder.
/// - Immutable per-frame context captured at submit time guarantees callback thread safety.
/// - Session generation tokens discard stale callbacks after codec/resolution reconfiguration.
/// - Handles non-contiguous CMBlockBuffers and dynamic AVCC/HVCC NAL length sizes cleanly.
/// - Automatically re-arms forced IDR delivery if a forced keyframe is dropped by VideoToolbox.
public final class VideoToolboxEncoder: @unchecked Sendable {
    private struct FrameContext: Sendable {
        let generation: UInt64
        let codec: WireVideoCodec
        let width: Int
        let height: Int
        let fps: Double
        let orientationDegrees: UInt16
        let forcedKeyframe: Bool
        let discontinuity: Bool
    }

    private struct Stats: Sendable {
        var bytesInWindow: Int = 0
        var lastWindowTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var bitrateKbps: Double = 0
        var droppedFrames: UInt64 = 0
    }

    private let encoderQueue = DispatchQueue(label: "com.gemcamera.vtencoder", qos: .userInteractive)
    private var compressionSession: VTCompressionSession?

    private var currentWidth: Int32 = 0
    private var currentHeight: Int32 = 0
    private var currentCodec: WireVideoCodec = .hevc
    private var currentBitrateBps: Int = 20_000_000
    private var currentFPS: Double = 30.0
    private var forceNextKeyframe = true
    private var pendingDiscontinuity = true
    private var timestampTracker = EncoderTimestampTracker()

    private static let maxPendingEncodeFrames = 3
    private let pendingEncodeLock = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let generationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let outputLock = OSAllocatedUnfairLock<(@Sendable (EncodedVideoAccessUnit) -> Void)?>(initialState: nil)
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())

    public init() {}

    deinit {
        generationLock.withLock { $0 &+= 1 }
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
    }

    public var measuredBitrateKbps: Double {
        statsLock.withLock { $0.bitrateKbps }
    }

    public var droppedFrames: UInt64 {
        statsLock.withLock { $0.droppedFrames }
    }

    public func setEncodedFrameHandler(_ handler: (@Sendable (EncodedVideoAccessUnit) -> Void)?) {
        outputLock.withLock { $0 = handler }
    }

    public func configure(codec: WireVideoCodec, bitrateKbps: Int, fps: Double) {
        encoderQueue.async { [weak self] in
            guard let self else { return }
            let clampedBps = max(1_000_000, min(bitrateKbps * 1000, 120_000_000))
            let sanitizedFPS = max(1.0, fps)
            let codecChanged = (codec != self.currentCodec)

            self.currentCodec = codec
            self.currentBitrateBps = clampedBps
            self.currentFPS = sanitizedFPS
            self.forceNextKeyframe = true

            if codecChanged {
                self.pendingDiscontinuity = true
                self.teardownSessionLocked()
            } else if let session = self.compressionSession {
                self.applyDynamicProperties(to: session)
            }
        }
    }

    public func requestKeyframe() {
        encoderQueue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    public func encode(frame: RawVideoFrame) {
        let width = Int32(CVPixelBufferGetWidth(frame.pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(frame.pixelBuffer))
        guard width > 0, height > 0 else { return }

        let admitted: Bool = pendingEncodeLock.withLock { count in
            if count >= Self.maxPendingEncodeFrames {
                return false
            }
            count += 1
            return true
        }
        guard admitted else {
            statsLock.withLock { $0.droppedFrames &+= 1 }
            return
        }

        encoderQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.pendingEncodeLock.withLock { count in
                    count = max(0, count - 1)
                }
            }

            let tsOutcome = self.timestampTracker.validate(pts: frame.pts)
            let validatedPTS: CMTime
            switch tsOutcome {
            case .dropInvalid:
                self.statsLock.withLock { $0.droppedFrames &+= 1 }
                return
            case .resetSessionRequired(let pts):
                self.pendingDiscontinuity = true
                self.teardownSessionLocked()
                self.timestampTracker.reset()
                _ = self.timestampTracker.validate(pts: pts)
                validatedPTS = pts
            case .accept(let pts):
                validatedPTS = pts
            }

            if self.compressionSession == nil || self.currentWidth != width || self.currentHeight != height {
                self.pendingDiscontinuity = true
                self.rebuildSessionLocked(width: width, height: height)
            }
            guard let session = self.compressionSession else {
                self.statsLock.withLock { $0.droppedFrames &+= 1 }
                return
            }

            let isForcedIDR = self.forceNextKeyframe
            let isDiscontinuity = self.pendingDiscontinuity
            var frameProps: CFDictionary?
            if isForcedIDR {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
                self.forceNextKeyframe = false
            }
            if isDiscontinuity {
                self.pendingDiscontinuity = false
            }

            let ctx = FrameContext(
                generation: self.generationLock.withLock { $0 },
                codec: self.currentCodec,
                width: Int(width),
                height: Int(height),
                fps: self.currentFPS,
                orientationDegrees: frame.orientationDegrees,
                forcedKeyframe: isForcedIDR,
                discontinuity: isDiscontinuity
            )

            let duration = (frame.duration.isValid && frame.duration.isNumeric && CMTimeGetSeconds(frame.duration) > 0)
                ? frame.duration
                : CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(ctx.fps)))))

            var infoFlags = VTEncodeInfoFlags()
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: frame.pixelBuffer,
                presentationTimeStamp: validatedPTS,
                duration: duration,
                frameProperties: frameProps,
                infoFlagsOut: &infoFlags
            ) { [weak self] cbStatus, cbInfoFlags, sampleBuffer in
                guard let self else { return }
                self.handleEncodeCallback(
                    status: cbStatus,
                    infoFlags: cbInfoFlags,
                    sampleBuffer: sampleBuffer,
                    context: ctx
                )
            }

            if status != noErr || infoFlags.contains(.frameDropped) {
                self.statsLock.withLock { $0.droppedFrames &+= 1 }
                if isForcedIDR {
                    self.forceNextKeyframe = true
                }
                if isDiscontinuity {
                    self.pendingDiscontinuity = true
                }
                if status != noErr {
                    self.pendingDiscontinuity = true
                    self.teardownSessionLocked()
                }
            }
        }
    }

    public func invalidate() {
        encoderQueue.async { [weak self] in
            self?.teardownSessionLocked()
            self?.timestampTracker.reset()
        }
    }

    // MARK: - Pure Annex-B Conversion (Testable)

    /// Converts AVCC / HVCC length-prefixed NAL stream bytes into Annex-B (`0x00 0x00 0x00 0x01`) framing.
    /// Supports 1-, 2-, and 4-byte NAL length headers and guards safely against truncated inputs.
    public static func convertLengthPrefixedToAnnexB(_ rawData: Data, nalLengthFieldSize: Int = 4) -> Data {
        guard nalLengthFieldSize == 1 || nalLengthFieldSize == 2 || nalLengthFieldSize == 4 else {
            return Data()
        }
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data()
        out.reserveCapacity(rawData.count + 16)

        rawData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let total = rawBuf.count
            var offset = 0

            while offset + nalLengthFieldSize <= total {
                var nalLength = 0
                for i in 0..<nalLengthFieldSize {
                    nalLength = (nalLength << 8) | Int(base[offset + i])
                }
                offset += nalLengthFieldSize
                guard nalLength > 0, offset + nalLength <= total else { break }

                out.append(contentsOf: startCode)
                out.append(base.advanced(by: offset), count: nalLength)
                offset += nalLength
            }
        }

        return out
    }

    // MARK: - Session Management (encoderQueue only)

    private func teardownSessionLocked() {
        generationLock.withLock { $0 &+= 1 }
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        currentWidth = 0
        currentHeight = 0
        forceNextKeyframe = true
    }

    private func rebuildSessionLocked(width: Int32, height: Int32) {
        teardownSessionLocked()

        let codecType: CMVideoCodecType = (currentCodec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var sessionOut: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else { return }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if currentCodec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }

        applyDynamicProperties(to: session)
        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        currentWidth = width
        currentHeight = height
        forceNextKeyframe = true
        pendingDiscontinuity = true
    }

    private func applyDynamicProperties(to session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: currentBitrateBps))
        let bytesPerSec = max(125_000, (currentBitrateBps / 8) * 15 / 10)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [bytesPerSec, 1] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: currentFPS))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(1, Int(round(currentFPS * 2.0)))))
    }

    // MARK: - Asynchronous VideoToolbox Output Callback (Arbitrary Thread Safe)

    private func handleEncodeCallback(
        status: OSStatus,
        infoFlags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?,
        context: FrameContext
    ) {
        // Drop callbacks from any invalidated or superseded encoder session generation.
        guard generationLock.withLock({ $0 }) == context.generation else { return }

        if status != noErr || infoFlags.contains(.frameDropped) || sampleBuffer == nil {
            statsLock.withLock { $0.droppedFrames &+= 1 }
            if context.forcedKeyframe || context.discontinuity {
                encoderQueue.async { [weak self] in
                    self?.forceNextKeyframe = true
                    if context.discontinuity {
                        self?.pendingDiscontinuity = true
                    }
                }
            }
            return
        }

        guard let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let isKeyframe = isSampleBufferKeyframe(sampleBuffer)
        let (paramSets, nalLengthSize) = extractParameterSets(from: formatDesc, codec: context.codec)

        if isKeyframe && paramSets.isEmpty {
            // Do not emit an undecodable keyframe without SPS/PPS(/VPS); re-arm forced IDR.
            statsLock.withLock { $0.droppedFrames &+= 1 }
            requestKeyframe()
            return
        }

        guard let contiguousPayload = extractContiguousBlockData(from: dataBuffer) else {
            statsLock.withLock { $0.droppedFrames &+= 1 }
            return
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexBBuffer = Data()
        var paramSetsBase64: [String] = []

        if isKeyframe {
            for ps in paramSets {
                annexBBuffer.append(contentsOf: startCode)
                annexBBuffer.append(ps)
                paramSetsBase64.append(ps.base64EncodedString())
            }
        }

        let convertedNALs = Self.convertLengthPrefixedToAnnexB(contiguousPayload, nalLengthFieldSize: nalLengthSize)
        guard !convertedNALs.isEmpty else {
            statsLock.withLock { $0.droppedFrames &+= 1 }
            return
        }
        annexBBuffer.append(convertedNALs)

        let annexBData = annexBBuffer
        let encodedByteCount = annexBData.count
        let now = CFAbsoluteTimeGetCurrent()
        statsLock.withLock { stats in
            stats.bytesInWindow += encodedByteCount
            let dt = now - stats.lastWindowTime
            if dt >= 0.5 {
                stats.bitrateKbps = (Double(stats.bytesInWindow) * 8.0 / dt) / 1000.0
                stats.bytesInWindow = 0
                stats.lastWindowTime = now
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        let ptsUs: Int64 = (pts.isValid && pts.isNumeric)
            ? CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
            : 0
        let durUs: UInt32
        if dur.isValid && dur.isNumeric && CMTimeGetSeconds(dur) > 0 {
            let scaled = CMTimeConvertScale(dur, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
            durUs = UInt32(max(1, min(scaled, Int64(UInt32.max))))
        } else {
            durUs = UInt32(max(1.0, round(1_000_000.0 / max(1.0, context.fps))))
        }

        let unit = EncodedVideoAccessUnit(
            ptsMicroseconds: ptsUs,
            durationMicroseconds: durUs,
            codec: context.codec,
            width: context.width,
            height: context.height,
            fps: context.fps,
            isKeyframe: isKeyframe,
            parameterSetsIncluded: !paramSetsBase64.isEmpty,
            isDiscontinuity: context.discontinuity,
            orientationDegrees: context.orientationDegrees,
            annexBData: annexBData,
            parameterSetsBase64: paramSetsBase64
        )

        outputLock.withLock { $0 }?(unit)
    }

    private func extractContiguousBlockData(from blockBuffer: CMBlockBuffer) -> Data? {
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return nil }

        var lengthAtOffset = 0
        var totalOut = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalOut,
            dataPointerOut: &pointer
        )

        if ptrStatus == kCMBlockBufferNoErr, let pointer, lengthAtOffset >= totalLength {
            return Data(bytes: pointer, count: totalLength)
        }

        // Non-contiguous CMBlockBuffer fallback: copy safely into a contiguous Data buffer.
        var copy = Data(count: totalLength)
        let copyStatus = copy.withUnsafeMutableBytes { dst -> OSStatus in
            guard let base = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
        }
        return copyStatus == kCMBlockBufferNoErr ? copy : nil
    }

    private func isSampleBufferKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    private func extractParameterSets(from formatDesc: CMFormatDescription, codec: WireVideoCodec) -> (sets: [Data], nalLengthSize: Int) {
        var result: [Data] = []
        var nalHeaderLen: Int32 = 4

        switch codec {
        case .h264:
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalHeaderLen
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let ptr, size > 0 {
                    result.append(Data(bytes: ptr, count: size))
                }
            }
        case .hevc:
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalHeaderLen
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let ptr, size > 0 {
                    result.append(Data(bytes: ptr, count: size))
                }
            }
        }

        let safeLen = (nalHeaderLen == 1 || nalHeaderLen == 2 || nalHeaderLen == 4) ? Int(nalHeaderLen) : 4
        return (result, safeLen)
    }
}
