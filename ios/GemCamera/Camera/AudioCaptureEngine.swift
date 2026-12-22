import AVFoundation
import Foundation
import os

public enum AudioCaptureError: LocalizedError, Sendable, Equatable {
    case noMicrophoneAvailable
    case inputCreationFailed(String)
    case cannotAddInput
    case cannotAddOutput

    public var errorDescription: String? {
        switch self {
        case .noMicrophoneAvailable:
            return "No built-in or external microphone is available."
        case .inputCreationFailed(let reason):
            return "Failed to initialize microphone input: \(reason)"
        case .cannotAddInput:
            return "The capture session rejected the microphone input."
        case .cannotAddOutput:
            return "AVCaptureAudioDataOutput cannot be attached to the capture session."
        }
    }
}

public struct AudioLevelSnapshot: Sendable, Equatable {
    public let leftRmsDbfs: Float
    public let leftPeakDbfs: Float
    public let rightRmsDbfs: Float
    public let rightPeakDbfs: Float

    public static let silent = AudioLevelSnapshot(
        leftRmsDbfs: -160,
        leftPeakDbfs: -160,
        rightRmsDbfs: -160,
        rightPeakDbfs: -160
    )
}

public struct CapturedAudioFrame: Sendable {
    public let ptsMicroseconds: Int64
    public let sampleRate: Double
    public let channels: Int
    public let sampleCount: Int
    public let pcmFloat32Interleaved: Data
}

/// Real-time audio capture, AVAudioSession microphone routing, zero-allocation PCM metering
/// (handles Int16, Int32, and Float32 formats), and Float32LE network packet export.
public final class AudioCaptureEngine: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.gemcamera.audio", qos: .userInteractive)
    private let output = AVCaptureAudioDataOutput()
    private var audioInput: AVCaptureDeviceInput?

    private let levelLock = OSAllocatedUnfairLock<AudioLevelSnapshot>(initialState: .silent)
    private let callbackLock = OSAllocatedUnfairLock<(@Sendable (CapturedAudioFrame) -> Void)?>(initialState: nil)
    private let configLock = OSAllocatedUnfairLock<(sampleRate: Double, channels: Int)>(initialState: (48_000, 2))
    private let attachedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public var isAttached: Bool {
        attachedLock.withLock { $0 }
    }

    public var latestLevels: AudioLevelSnapshot {
        levelLock.withLock { $0 }
    }

    public var activeAudioFormat: (sampleRate: Double, channels: Int) {
        configLock.withLock { $0 }
    }

    public func setAudioFrameHandler(_ handler: (@Sendable (CapturedAudioFrame) -> Void)?) {
        callbackLock.withLock { $0 = handler }
    }

    public func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .videoRecording,
            options: [.allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers, .defaultToSpeaker]
        )
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
    }

    public func reactivateAudioSession() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    /// Selects a specific microphone input or data source ID (format: "portUID" or "portUID::dataSourceID").
    public func selectMicrophone(id: String) throws {
        let audioSession = AVAudioSession.sharedInstance()
        let components = id.components(separatedBy: "::")
        let portUID = components[0]
        let sourceID = components.count > 1 ? Int(components[1]) : nil

        guard let targetPort = audioSession.availableInputs?.first(where: { $0.uid == portUID }) else {
            throw CameraEngineError.configuration("Requested microphone '\(id)' is not connected.")
        }
        try audioSession.setPreferredInput(targetPort)

        if let sourceID, let targetSource = targetPort.dataSources?.first(where: { $0.dataSourceID.intValue == sourceID }) {
            try targetPort.setPreferredDataSource(targetSource)
        }
    }

    /// Must be called on the AVCaptureSession serial queue inside beginConfiguration/commitConfiguration.
    /// Throws an explicit AudioCaptureError on any failure and rolls back partial attachment cleanly.
    public func attach(to session: AVCaptureSession) throws {
        var newlyAddedInput: AVCaptureDeviceInput?

        if let existing = audioInput, session.inputs.contains(existing) {
            // Existing audio input is already attached to this session.
        } else {
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            )
            guard let micDevice = discovery.devices.first else {
                attachedLock.withLock { $0 = false }
                throw AudioCaptureError.noMicrophoneAvailable
            }

            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: micDevice)
            } catch {
                attachedLock.withLock { $0 = false }
                throw AudioCaptureError.inputCreationFailed(error.localizedDescription)
            }

            guard session.canAddInput(input) else {
                attachedLock.withLock { $0 = false }
                throw AudioCaptureError.cannotAddInput
            }
            session.addInput(input)
            newlyAddedInput = input
        }

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                if let added = newlyAddedInput, session.inputs.contains(added) {
                    session.removeInput(added)
                }
                attachedLock.withLock { $0 = false }
                throw AudioCaptureError.cannotAddOutput
            }
            session.addOutput(output)
        }

        if let added = newlyAddedInput {
            audioInput = added
        }
        output.setSampleBufferDelegate(self, queue: audioQueue)
        attachedLock.withLock { $0 = true }
    }

    public func detach(from session: AVCaptureSession) {
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.outputs.contains(output) {
            session.removeOutput(output)
        }
        if let audioInput, session.inputs.contains(audioInput) {
            session.removeInput(audioInput)
            self.audioInput = nil
        }
        attachedLock.withLock { $0 = false }
        levelLock.withLock { $0 = .silent }
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
        let numFrames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numFrames > 0 else { return }

        configLock.withLock { $0 = (sampleRate, channels) }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return }

        var lengthAtOffset = 0
        var totalOut = 0
        var rawPointer: UnsafeMutablePointer<Int8>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalOut,
            dataPointerOut: &rawPointer
        )

        var contiguousCopy: Data?
        if ptrStatus != kCMBlockBufferNoErr || rawPointer == nil || lengthAtOffset < totalLength {
            var copy = Data(count: totalLength)
            let copyStatus = copy.withUnsafeMutableBytes { dst -> OSStatus in
                guard let base = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return }
            contiguousCopy = copy
        }

        let totalSamples = numFrames * channels
        var floatOutput = Data(count: totalSamples * MemoryLayout<Float>.size)

        var leftSum: Double = 0
        var rightSum: Double = 0
        var leftPeak: Float = 0
        var rightPeak: Float = 0

        if let contiguousCopy {
            contiguousCopy.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                convertAndMeterPCM(
                    srcRaw: base,
                    srcBytes: totalLength,
                    asbd: asbd,
                    numFrames: numFrames,
                    channels: channels,
                    floatOutput: &floatOutput,
                    leftSum: &leftSum,
                    rightSum: &rightSum,
                    leftPeak: &leftPeak,
                    rightPeak: &rightPeak
                )
            }
        } else if let rawPointer {
            convertAndMeterPCM(
                srcRaw: UnsafeRawPointer(rawPointer),
                srcBytes: totalLength,
                asbd: asbd,
                numFrames: numFrames,
                channels: channels,
                floatOutput: &floatOutput,
                leftSum: &leftSum,
                rightSum: &rightSum,
                leftPeak: &leftPeak,
                rightPeak: &rightPeak
            )
        }

        let framesD = Double(max(1, numFrames))
        let lRms = sqrt(leftSum / framesD)
        let rRms = channels > 1 ? sqrt(rightSum / framesD) : lRms
        let rPeak = channels > 1 ? rightPeak : leftPeak

        let levels = AudioLevelSnapshot(
            leftRmsDbfs: toDbfs(Float(lRms)),
            leftPeakDbfs: toDbfs(leftPeak),
            rightRmsDbfs: toDbfs(Float(rRms)),
            rightPeakDbfs: toDbfs(rPeak)
        )
        levelLock.withLock { $0 = levels }

        if let handler = callbackLock.withLock({ $0 }) {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let ptsUs = pts.isValid && pts.isNumeric
                ? CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
                : 0
            handler(CapturedAudioFrame(
                ptsMicroseconds: ptsUs,
                sampleRate: sampleRate,
                channels: channels,
                sampleCount: numFrames,
                pcmFloat32Interleaved: floatOutput
            ))
        }
    }

    private func convertAndMeterPCM(
        srcRaw: UnsafeRawPointer,
        srcBytes: Int,
        asbd: AudioStreamBasicDescription,
        numFrames: Int,
        channels: Int,
        floatOutput: inout Data,
        leftSum: inout Double,
        rightSum: inout Double,
        leftPeak: inout Float,
        rightPeak: inout Float
    ) {
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let totalSamples = numFrames * channels

        floatOutput.withUnsafeMutableBytes { outRaw in
            let outFloats = outRaw.bindMemory(to: Float.self)

            if isFloat && bits == 32 {
                let sampleCount = min(srcBytes / MemoryLayout<Float>.size, totalSamples)
                let src = srcRaw.bindMemory(to: Float.self, capacity: sampleCount)
                for frame in 0..<numFrames {
                    for ch in 0..<channels {
                        let srcIndex = isNonInterleaved ? (ch * numFrames + frame) : (frame * channels + ch)
                        let dstIndex = frame * channels + ch
                        guard srcIndex < sampleCount, dstIndex < outFloats.count else { continue }
                        let val = src[srcIndex].isFinite ? src[srcIndex] : 0
                        outFloats[dstIndex] = val
                        accumulate(val: val, channel: ch, leftSum: &leftSum, rightSum: &rightSum, leftPeak: &leftPeak, rightPeak: &rightPeak)
                    }
                }
            } else if isSignedInt && bits == 16 {
                let sampleCount = min(srcBytes / MemoryLayout<Int16>.size, totalSamples)
                let scale: Float = 1.0 / 32768.0
                let src = srcRaw.bindMemory(to: Int16.self, capacity: sampleCount)
                for frame in 0..<numFrames {
                    for ch in 0..<channels {
                        let srcIndex = isNonInterleaved ? (ch * numFrames + frame) : (frame * channels + ch)
                        let dstIndex = frame * channels + ch
                        guard srcIndex < sampleCount, dstIndex < outFloats.count else { continue }
                        let val = Float(src[srcIndex]) * scale
                        outFloats[dstIndex] = val
                        accumulate(val: val, channel: ch, leftSum: &leftSum, rightSum: &rightSum, leftPeak: &leftPeak, rightPeak: &rightPeak)
                    }
                }
            } else if isSignedInt && bits == 32 {
                let sampleCount = min(srcBytes / MemoryLayout<Int32>.size, totalSamples)
                let scale: Float = 1.0 / 2147483648.0
                let src = srcRaw.bindMemory(to: Int32.self, capacity: sampleCount)
                for frame in 0..<numFrames {
                    for ch in 0..<channels {
                        let srcIndex = isNonInterleaved ? (ch * numFrames + frame) : (frame * channels + ch)
                        let dstIndex = frame * channels + ch
                        guard srcIndex < sampleCount, dstIndex < outFloats.count else { continue }
                        let val = Float(src[srcIndex]) * scale
                        outFloats[dstIndex] = val
                        accumulate(val: val, channel: ch, leftSum: &leftSum, rightSum: &rightSum, leftPeak: &leftPeak, rightPeak: &rightPeak)
                    }
                }
            }
        }
    }

    @inline(__always)
    private func accumulate(
        val: Float,
        channel: Int,
        leftSum: inout Double,
        rightSum: inout Double,
        leftPeak: inout Float,
        rightPeak: inout Float
    ) {
        let absVal = abs(val)
        if channel == 0 {
            leftSum += Double(val * val)
            if absVal > leftPeak { leftPeak = absVal }
        } else if channel == 1 {
            rightSum += Double(val * val)
            if absVal > rightPeak { rightPeak = absVal }
        }
    }

    @inline(__always)
    private func toDbfs(_ linear: Float) -> Float {
        guard linear > 1e-8 else { return -160.0 }
        return max(-160.0, min(0.0, 20.0 * log10f(linear)))
    }
}
