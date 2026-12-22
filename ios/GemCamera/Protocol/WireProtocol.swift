import Foundation

public enum GemProtocolConstants {
    public static let protocolVersion: UInt8 = 1
    public static let magic: UInt32 = 0x47454D31 // "GEM1"
    public static let defaultTCPPort: UInt16 = 48210
    public static let bonjourServiceType = "_gemcamera._tcp"
    public static let maxPayloadLength: UInt32 = 16 * 1024 * 1024
}

public enum GemPacketType: UInt8, Codable, Sendable, CaseIterable {
    case hello = 1
    case capabilityManifest = 2
    case stateSnapshot = 3
    case commandRequest = 4
    case commandAck = 5
    case videoConfig = 10
    case videoFrame = 11
    case depthFrame = 12
    case audioConfig = 20
    case audioFrame = 21
    case telemetry = 30
    case heartbeatPing = 40
    case heartbeatPong = 41
    case errorReport = 50
}

public struct GemPacketFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let compressed = GemPacketFlags(rawValue: 1 << 0)
    public static let urgent = GemPacketFlags(rawValue: 1 << 1)
}

public struct GemPacketHeader: Equatable, Sendable {
    public static let byteCount = 16

    public let version: UInt8
    public let packetType: GemPacketType
    public let flags: UInt16
    public let payloadLength: UInt32
    public let sequenceNumber: UInt32

    public init(
        version: UInt8 = GemProtocolConstants.protocolVersion,
        packetType: GemPacketType,
        flags: UInt16 = 0,
        payloadLength: UInt32,
        sequenceNumber: UInt32
    ) {
        self.version = version
        self.packetType = packetType
        self.flags = flags
        self.payloadLength = payloadLength
        self.sequenceNumber = sequenceNumber
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteCount)
        data.appendBE(GemProtocolConstants.magic)
        data.append(version)
        data.append(packetType.rawValue)
        data.appendBE(flags)
        data.appendBE(payloadLength)
        data.appendBE(sequenceNumber)
        return data
    }

    public static func decode(_ data: Data) throws -> GemPacketHeader {
        guard data.count >= byteCount else { throw WireError.incompleteHeader }
        guard let magic = data.readBE(UInt32.self, at: 0), magic == GemProtocolConstants.magic else {
            throw WireError.badMagic
        }
        let version = data[data.startIndex + 4]
        guard version == GemProtocolConstants.protocolVersion else {
            throw WireError.unsupportedVersion(version)
        }
        let rawType = data[data.startIndex + 5]
        guard let packetType = GemPacketType(rawValue: rawType) else {
            throw WireError.unknownPacketType(rawType)
        }
        guard
            let flags = data.readBE(UInt16.self, at: 6),
            let payloadLength = data.readBE(UInt32.self, at: 8),
            let sequenceNumber = data.readBE(UInt32.self, at: 12)
        else {
            throw WireError.incompleteHeader
        }
        guard payloadLength <= GemProtocolConstants.maxPayloadLength else {
            throw WireError.payloadTooLarge(payloadLength)
        }
        return GemPacketHeader(
            version: version,
            packetType: packetType,
            flags: flags,
            payloadLength: payloadLength,
            sequenceNumber: sequenceNumber
        )
    }
}

public enum WireVideoCodec: UInt8, Codable, Sendable {
    case h264 = 1
    case hevc = 2

    public var stringValue: String {
        switch self {
        case .h264: return "h264"
        case .hevc: return "hevc"
        }
    }

    public init?(stringValue: String) {
        switch stringValue.lowercased() {
        case "h264": self = .h264
        case "hevc", "h265": self = .hevc
        default: return nil
        }
    }
}

public struct VideoFrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let keyframe = VideoFrameFlags(rawValue: 1 << 0)
    public static let parameterSetsIncluded = VideoFrameFlags(rawValue: 1 << 1)
    public static let discontinuity = VideoFrameFlags(rawValue: 1 << 2)
}

public struct VideoFrameHeader: Equatable, Sendable {
    public static let byteCount = 16

    public let ptsMicroseconds: Int64
    public let durationMicroseconds: UInt32
    public let codec: WireVideoCodec
    public let frameFlags: VideoFrameFlags
    public let orientationDegrees: UInt16

    public init(
        ptsMicroseconds: Int64,
        durationMicroseconds: UInt32,
        codec: WireVideoCodec,
        frameFlags: VideoFrameFlags,
        orientationDegrees: UInt16
    ) {
        self.ptsMicroseconds = ptsMicroseconds
        self.durationMicroseconds = durationMicroseconds
        self.codec = codec
        self.frameFlags = frameFlags
        self.orientationDegrees = orientationDegrees
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteCount)
        data.appendBE(UInt64(bitPattern: ptsMicroseconds))
        data.appendBE(durationMicroseconds)
        data.append(codec.rawValue)
        data.append(frameFlags.rawValue)
        data.appendBE(orientationDegrees)
        return data
    }

    public static func decode(_ data: Data) throws -> VideoFrameHeader {
        guard data.count >= byteCount else { throw WireError.incompletePayload }
        guard
            let ptsRaw = data.readBE(UInt64.self, at: 0),
            let duration = data.readBE(UInt32.self, at: 8),
            let orientation = data.readBE(UInt16.self, at: 14)
        else {
            throw WireError.incompletePayload
        }
        let codecRaw = data[data.startIndex + 12]
        guard let codec = WireVideoCodec(rawValue: codecRaw) else {
            throw WireError.invalidMediaHeader("Unknown video codec byte: \(codecRaw)")
        }
        let flags = VideoFrameFlags(rawValue: data[data.startIndex + 13])
        return VideoFrameHeader(
            ptsMicroseconds: Int64(bitPattern: ptsRaw),
            durationMicroseconds: duration,
            codec: codec,
            frameFlags: flags,
            orientationDegrees: orientation
        )
    }
}

public enum WireAudioCodec: UInt8, Codable, Sendable {
    case pcmF32LE = 1
    case aacLC = 2
}

public struct AudioFrameHeader: Equatable, Sendable {
    public static let byteCount = 12

    public let ptsMicroseconds: Int64
    public let sampleCount: UInt16
    public let channels: UInt8
    public let codec: WireAudioCodec

    public init(ptsMicroseconds: Int64, sampleCount: UInt16, channels: UInt8, codec: WireAudioCodec) {
        self.ptsMicroseconds = ptsMicroseconds
        self.sampleCount = sampleCount
        self.channels = channels
        self.codec = codec
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteCount)
        data.appendBE(UInt64(bitPattern: ptsMicroseconds))
        data.appendBE(sampleCount)
        data.append(channels)
        data.append(codec.rawValue)
        return data
    }

    public static func decode(_ data: Data) throws -> AudioFrameHeader {
        guard data.count >= byteCount else { throw WireError.incompletePayload }
        guard
            let ptsRaw = data.readBE(UInt64.self, at: 0),
            let sampleCount = data.readBE(UInt16.self, at: 8)
        else {
            throw WireError.incompletePayload
        }
        let channels = data[data.startIndex + 10]
        let codecRaw = data[data.startIndex + 11]
        guard let codec = WireAudioCodec(rawValue: codecRaw) else {
            throw WireError.invalidMediaHeader("Unknown audio codec byte: \(codecRaw)")
        }
        return AudioFrameHeader(
            ptsMicroseconds: Int64(bitPattern: ptsRaw),
            sampleCount: sampleCount,
            channels: channels,
            codec: codec
        )
    }
}

public struct GemPacket: Equatable, Sendable {
    public let header: GemPacketHeader
    public let payload: Data

    public init(header: GemPacketHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }

    public func encode() -> Data {
        var out = Data(capacity: GemPacketHeader.byteCount + payload.count)
        out.append(header.encode())
        out.append(payload)
        return out
    }
}

/// Stateful TCP stream deframer that handles partial reads and coalesced packets safely.
public struct GemPacketDeframer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) throws -> [GemPacket] {
        buffer.append(chunk)
        var packets: [GemPacket] = []

        while buffer.count >= GemPacketHeader.byteCount {
            let headerSlice = buffer.prefix(GemPacketHeader.byteCount)
            let header = try GemPacketHeader.decode(headerSlice)
            let totalSize = GemPacketHeader.byteCount + Int(header.payloadLength)
            guard buffer.count >= totalSize else { break }

            let payloadStart = buffer.startIndex + GemPacketHeader.byteCount
            let payloadEnd = buffer.startIndex + totalSize
            let payload = Data(buffer[payloadStart..<payloadEnd])
            packets.append(GemPacket(header: header, payload: payload))
            buffer.removeFirst(totalSize)
        }

        if buffer.isEmpty {
            buffer.removeAll(keepingCapacity: false)
        }

        return packets
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}

public enum WireError: Error, Equatable, Sendable, LocalizedError {
    case incompleteHeader
    case incompletePayload
    case badMagic
    case unsupportedVersion(UInt8)
    case unknownPacketType(UInt8)
    case payloadTooLarge(UInt32)
    case invalidMediaHeader(String)

    public var errorDescription: String? {
        switch self {
        case .incompleteHeader: return "Incomplete GEM1 packet header."
        case .incompletePayload: return "Incomplete GEM1 media payload."
        case .badMagic: return "Invalid GEM1 magic bytes."
        case .unsupportedVersion(let v): return "Unsupported protocol version: \(v)."
        case .unknownPacketType(let t): return "Unknown packet type: \(t)."
        case .payloadTooLarge(let n): return "Payload exceeds 16 MB limit: \(n) bytes."
        case .invalidMediaHeader(let m): return m
        }
    }
}

// MARK: - Control Messages (JSON Payloads matching gem_protocol_v1.json)

public struct HelloMessage: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let appName: String
    public let appVersion: String
    public let osVersion: String
    public let deviceModel: String
    public let deviceName: String

    public init(
        protocolVersion: Int = Int(GemProtocolConstants.protocolVersion),
        appName: String,
        appVersion: String,
        osVersion: String,
        deviceModel: String,
        deviceName: String
    ) {
        self.protocolVersion = protocolVersion
        self.appName = appName
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.deviceName = deviceName
    }
}

public struct VideoConfigMessage: Codable, Sendable, Equatable {
    public let codec: String
    public let width: Int
    public let height: Int
    public let fps: Double
    public let bitrateKbps: Int
    public let colorPrimaries: String
    public let parameterSetsBase64: [String]

    public init(
        codec: String,
        width: Int,
        height: Int,
        fps: Double,
        bitrateKbps: Int,
        colorPrimaries: String = "bt709",
        parameterSetsBase64: [String]
    ) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.colorPrimaries = colorPrimaries
        self.parameterSetsBase64 = parameterSetsBase64
    }
}

public struct AudioConfigMessage: Codable, Sendable, Equatable {
    public let sampleRate: Double
    public let channels: Int
    public let codec: String
    public let bitsPerSample: Int

    public init(sampleRate: Double, channels: Int, codec: String = "pcm_f32le", bitsPerSample: Int = 32) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.codec = codec
        self.bitsPerSample = bitsPerSample
    }
}

public struct StateSnapshot: Codable, Sendable, Equatable {
    public let stateRevision: UInt64
    public let ackCommandId: String?
    public let cameraId: String
    public let captureMode: String
    public let width: Int
    public let height: Int
    public let fps: Int
    public let codec: String
    public let bitrateKbps: Int
    public let zoomFactor: Double
    public let focusMode: String
    public let lensPosition: Float
    public let exposureMode: String
    public let iso: Float
    public let exposureDurationSeconds: Double
    public let exposureBias: Float
    public let whiteBalanceMode: String
    public let temperatureKelvin: Float
    public let tint: Float
    public let physicalLensAperture: Float
    public let simulatedAperture: Float?
    public let isSimulatedApertureSupported: Bool
    public let stabilizationMode: String
    public let torchEnabled: Bool
    public let torchLevel: Float
    public let orientationDegrees: Int
    public let microphoneId: String
    public let isAudioAttached: Bool
    public let audioErrorMessage: String?
    public let isRecordingLocal: Bool
    public let isCinematicMetadataRecording: Bool
    public let warningMessage: String?

    public init(
        stateRevision: UInt64,
        ackCommandId: String? = nil,
        cameraId: String,
        captureMode: String,
        width: Int,
        height: Int,
        fps: Int,
        codec: String,
        bitrateKbps: Int,
        zoomFactor: Double,
        focusMode: String,
        lensPosition: Float,
        exposureMode: String,
        iso: Float,
        exposureDurationSeconds: Double,
        exposureBias: Float,
        whiteBalanceMode: String,
        temperatureKelvin: Float,
        tint: Float,
        physicalLensAperture: Float,
        simulatedAperture: Float?,
        isSimulatedApertureSupported: Bool,
        stabilizationMode: String,
        torchEnabled: Bool,
        torchLevel: Float,
        orientationDegrees: Int,
        microphoneId: String,
        isAudioAttached: Bool = true,
        audioErrorMessage: String? = nil,
        isRecordingLocal: Bool,
        isCinematicMetadataRecording: Bool,
        warningMessage: String? = nil
    ) {
        self.stateRevision = stateRevision
        self.ackCommandId = ackCommandId
        self.cameraId = cameraId
        self.captureMode = captureMode
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.bitrateKbps = bitrateKbps
        self.zoomFactor = zoomFactor
        self.focusMode = focusMode
        self.lensPosition = lensPosition
        self.exposureMode = exposureMode
        self.iso = iso
        self.exposureDurationSeconds = exposureDurationSeconds
        self.exposureBias = exposureBias
        self.whiteBalanceMode = whiteBalanceMode
        self.temperatureKelvin = temperatureKelvin
        self.tint = tint
        self.physicalLensAperture = physicalLensAperture
        self.simulatedAperture = simulatedAperture
        self.isSimulatedApertureSupported = isSimulatedApertureSupported
        self.stabilizationMode = stabilizationMode
        self.torchEnabled = torchEnabled
        self.torchLevel = torchLevel
        self.orientationDegrees = orientationDegrees
        self.microphoneId = microphoneId
        self.isAudioAttached = isAudioAttached
        self.audioErrorMessage = audioErrorMessage
        self.isRecordingLocal = isRecordingLocal
        self.isCinematicMetadataRecording = isCinematicMetadataRecording
        self.warningMessage = warningMessage
    }
}

public enum CommandAction: String, Codable, Sendable {
    case selectCamera
    case setCaptureMode
    case setFormat
    case setCodecAndBitrate
    case setZoom
    case setFocus
    case setExposure
    case setWhiteBalance
    case setSimulatedAperture
    case setStabilization
    case setTorch
    case setOrientation
    case setMicrophone
    case setRecording
    case requestKeyframe
}

public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSONValue type")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }
    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }
    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
}

public struct CommandRequest: Codable, Sendable, Equatable {
    public let commandId: String
    public let baseRevision: UInt64
    public let action: CommandAction
    public let parameters: [String: JSONValue]

    public init(
        commandId: String = UUID().uuidString,
        baseRevision: UInt64,
        action: CommandAction,
        parameters: [String: JSONValue] = [:]
    ) {
        self.commandId = commandId
        self.baseRevision = baseRevision
        self.action = action
        self.parameters = parameters
    }
}

public enum CommandAckStatus: String, Codable, Sendable {
    case applied
    case clamped
    case rejected
}

public struct CommandAck: Codable, Sendable, Equatable {
    public let commandId: String
    public let status: CommandAckStatus
    public let reason: String?
    public let newRevision: UInt64

    public init(commandId: String, status: CommandAckStatus, reason: String? = nil, newRevision: UInt64) {
        self.commandId = commandId
        self.status = status
        self.reason = reason
        self.newRevision = newRevision
    }
}

public struct TelemetryMessage: Codable, Sendable, Equatable {
    public let batteryLevel: Float
    public let thermalState: String
    public let actualFps: Double
    public let encodedBitrateKbps: Double
    public let droppedFrames: UInt64
    public let leftRmsDbfs: Float
    public let leftPeakDbfs: Float
    public let rightRmsDbfs: Float
    public let rightPeakDbfs: Float
    public let transportKind: String

    public init(
        batteryLevel: Float,
        thermalState: String,
        actualFps: Double,
        encodedBitrateKbps: Double,
        droppedFrames: UInt64,
        leftRmsDbfs: Float,
        leftPeakDbfs: Float,
        rightRmsDbfs: Float,
        rightPeakDbfs: Float,
        transportKind: String
    ) {
        self.batteryLevel = batteryLevel
        self.thermalState = thermalState
        self.actualFps = actualFps
        self.encodedBitrateKbps = encodedBitrateKbps
        self.droppedFrames = droppedFrames
        self.leftRmsDbfs = leftRmsDbfs
        self.leftPeakDbfs = leftPeakDbfs
        self.rightRmsDbfs = rightRmsDbfs
        self.rightPeakDbfs = rightPeakDbfs
        self.transportKind = transportKind
    }
}

public struct HeartbeatMessage: Codable, Sendable, Equatable {
    public let senderTimestampMicroseconds: Int64

    public init(senderTimestampMicroseconds: Int64) {
        self.senderTimestampMicroseconds = senderTimestampMicroseconds
    }
}

public struct ErrorReportMessage: Codable, Sendable, Equatable {
    public let code: String
    public let severity: String
    public let message: String
    public let recoverable: Bool

    public init(code: String, severity: String, message: String, recoverable: Bool) {
        self.code = code
        self.severity = severity
        self.message = message
        self.recoverable = recoverable
    }
}

// MARK: - Big-Endian Safe Data Helpers (Slice-Safe)

public extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    func readBE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T? {
        let size = MemoryLayout<T>.size
        guard offset >= 0, count >= offset + size else { return nil }
        let start = startIndex + offset
        let end = start + size
        return self[start..<end].reduce(T.zero) { ($0 << 8) | T($1) }
    }
}
