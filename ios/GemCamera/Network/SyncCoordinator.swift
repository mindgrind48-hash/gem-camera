import Combine
import Foundation
import UIKit
import os

/// Authoritative coordinator bridging CameraEngine, VideoToolboxEncoder, AudioCaptureEngine,
/// and TransportServer with loop-free monotonic stateRevision synchronization.
@MainActor
public final class SyncCoordinator: ObservableObject {
    public let camera: CameraEngine
    public let encoder = VideoToolboxEncoder()
    public let transport = TransportServer()

    @Published public private(set) var connectionState: TransportConnectionState = .stopped
    @Published public private(set) var peerName: String = "Waiting for Studio"
    @Published public private(set) var transportKind: String = "Idle"
    @Published public private(set) var selectedCodec: WireVideoCodec = .hevc
    @Published public private(set) var targetBitrateKbps: Int = 20_000
    @Published public private(set) var measuredBitrateKbps: Double = 0
    @Published public private(set) var stateRevision: UInt64 = 0

    private struct StreamConfigSyncState: Sendable {
        var lastVideoConfigKey: String = ""
        var lastAudioConfigKey: String = ""
        var targetBitrateKbps: Int = 20_000
    }

    private let streamConfigLock = OSAllocatedUnfairLock(initialState: StreamConfigSyncState())
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private nonisolated(unsafe) var telemetryTimer: Timer?
    private var remoteCommandDepth = 0

    public init(camera: CameraEngine = CameraEngine()) {
        self.camera = camera
        wirePipelines()
    }

    deinit {
        telemetryTimer?.invalidate()
    }

    public func start() async {
        transport.start(port: GemProtocolConstants.defaultTCPPort)
        await camera.requestPermissionsAndStart()
        encoder.configure(codec: selectedCodec, bitrateKbps: targetBitrateKbps, fps: Double(camera.selectedFPS))
        startTelemetryBroadcast()
    }

    public func handleSceneBecameActive() async {
        if case .stopped = connectionState {
            transport.start(port: GemProtocolConstants.defaultTCPPort)
        } else if case .failed = connectionState {
            transport.start(port: GemProtocolConstants.defaultTCPPort)
        }
        await camera.handleSceneBecameActive()
    }

    public func setCodec(_ codec: WireVideoCodec, bitrateKbps: Int? = nil) {
        selectedCodec = codec
        if let br = bitrateKbps {
            targetBitrateKbps = max(2_000, min(br, 100_000))
        }
        let updatedBitrate = targetBitrateKbps
        streamConfigLock.withLock { state in
            state.targetBitrateKbps = updatedBitrate
            state.lastVideoConfigKey = ""
        }
        encoder.configure(codec: selectedCodec, bitrateKbps: targetBitrateKbps, fps: Double(camera.selectedFPS))
        broadcastStateSnapshot(ackCommandId: nil)
    }

    /// Processes a remote CommandRequest from Gem Camera Studio, returning CommandAck and updated revision.
    public func handleCommandRequest(_ request: CommandRequest) async -> CommandAck {
        remoteCommandDepth += 1
        defer { remoteCommandDepth = max(0, remoteCommandDepth - 1) }

        var status: CommandAckStatus = .applied
        var reason: String?

        switch request.action {
        case .selectCamera:
            if let camId = request.parameters["cameraId"]?.stringValue {
                let opResult = await camera.selectCamera(id: camId)
                applyOperationResult(opResult, status: &status, reason: &reason)
                if status != .rejected {
                    streamConfigLock.withLock { $0.lastVideoConfigKey = "" }
                    encoder.configure(codec: selectedCodec, bitrateKbps: targetBitrateKbps, fps: Double(camera.selectedFPS))
                }
            } else {
                status = .rejected; reason = "Missing cameraId parameter."
            }

        case .setCaptureMode:
            if let raw = request.parameters["mode"]?.stringValue, let mode = CaptureMode(rawValue: raw) {
                let opResult = await camera.setCaptureMode(mode)
                applyOperationResult(opResult, status: &status, reason: &reason)
                if status != .rejected {
                    streamConfigLock.withLock { $0.lastVideoConfigKey = "" }
                    encoder.configure(codec: selectedCodec, bitrateKbps: targetBitrateKbps, fps: Double(camera.selectedFPS))
                }
            } else {
                status = .rejected; reason = "Invalid capture mode."
            }

        case .setFormat:
            let w = request.parameters["width"]?.intValue ?? camera.selectedResolution.width
            let h = request.parameters["height"]?.intValue ?? camera.selectedResolution.height
            let fps = request.parameters["fps"]?.intValue ?? camera.selectedFPS
            if w <= 0 || h <= 0 || fps <= 0 {
                status = .rejected; reason = "Invalid resolution or frame rate parameters."
            } else {
                let opResult = await camera.setFormat(resolution: VideoResolution(width: w, height: h), fps: fps)
                applyOperationResult(opResult, status: &status, reason: &reason)
                if status != .rejected {
                    streamConfigLock.withLock { $0.lastVideoConfigKey = "" }
                    encoder.configure(codec: selectedCodec, bitrateKbps: targetBitrateKbps, fps: Double(camera.selectedFPS))
                }
            }

        case .setCodecAndBitrate:
            let codecStr = request.parameters["codec"]?.stringValue ?? selectedCodec.stringValue
            guard let codec = WireVideoCodec(stringValue: codecStr) else {
                return sendAckAndSnapshot(commandId: request.commandId, status: .rejected, reason: "Unsupported codec '\(codecStr)'.")
            }
            let br = request.parameters["bitrateKbps"]?.intValue ?? targetBitrateKbps
            let clamped = max(2_000, min(br, 100_000))
            if clamped != br { status = .clamped; reason = "Bitrate clamped to 2000–100000 kbps." }
            selectedCodec = codec
            targetBitrateKbps = clamped
            streamConfigLock.withLock { state in
                state.targetBitrateKbps = clamped
                state.lastVideoConfigKey = ""
            }
            encoder.configure(codec: codec, bitrateKbps: clamped, fps: Double(camera.selectedFPS))

        case .setZoom:
            if let zoom = request.parameters["zoomFactor"]?.doubleValue, zoom.isFinite {
                let opResult = camera.setZoom(zoom)
                applyOperationResult(opResult, status: &status, reason: &reason)
            } else {
                status = .rejected; reason = "Missing or invalid zoomFactor."
            }

        case .setFocus:
            let mode = request.parameters["mode"]?.stringValue ?? "continuousAuto"
            let pos = request.parameters["lensPosition"]?.doubleValue.map(Float.init)
            let poi: CGPoint?
            if let px = request.parameters["pointX"]?.doubleValue,
               let py = request.parameters["pointY"]?.doubleValue {
                poi = CGPoint(x: px, y: py)
            } else {
                poi = nil
            }
            let style = request.parameters["cinematicFocusStyle"]?.stringValue
                .flatMap(CinematicTapFocusStyle.init(rawValue:)) ?? .trackingStrong
            let opResult = await camera.setFocus(
                mode: mode,
                lensPosition: pos,
                pointOfInterest: poi,
                cinematicStyle: style
            )
            applyOperationResult(opResult, status: &status, reason: &reason)

        case .setExposure:
            let mode = request.parameters["mode"]?.stringValue ?? "continuousAuto"
            let iso = request.parameters["iso"]?.doubleValue.map(Float.init)
            let dur = request.parameters["exposureDurationSeconds"]?.doubleValue
            let bias = request.parameters["exposureBias"]?.doubleValue.map(Float.init)
            let opResult = camera.setExposure(mode: mode, iso: iso, durationSeconds: dur, bias: bias)
            applyOperationResult(opResult, status: &status, reason: &reason)

        case .setWhiteBalance:
            let mode = request.parameters["mode"]?.stringValue ?? "continuousAuto"
            let temp = request.parameters["temperatureKelvin"]?.doubleValue.map(Float.init)
            let tint = request.parameters["tint"]?.doubleValue.map(Float.init)
            let opResult = camera.setWhiteBalance(mode: mode, temperatureKelvin: temp, tint: tint)
            applyOperationResult(opResult, status: &status, reason: &reason)

        case .setSimulatedAperture:
            if let ap = request.parameters["simulatedAperture"]?.doubleValue, ap.isFinite {
                let opResult = camera.setSimulatedAperture(Float(ap))
                applyOperationResult(opResult, status: &status, reason: &reason)
            } else {
                status = .rejected; reason = "Missing or invalid simulatedAperture."
            }

        case .setStabilization:
            if let mode = request.parameters["mode"]?.stringValue {
                let opResult = camera.setStabilization(mode)
                applyOperationResult(opResult, status: &status, reason: &reason)
            } else {
                status = .rejected; reason = "Missing stabilization mode."
            }

        case .setTorch:
            let enabled = request.parameters["enabled"]?.boolValue ?? false
            let level = request.parameters["level"]?.doubleValue.map(Float.init)
            let opResult = camera.setTorch(enabled: enabled, level: level)
            applyOperationResult(opResult, status: &status, reason: &reason)

        case .setOrientation:
            if let deg = request.parameters["degrees"]?.intValue {
                let opResult = camera.setOrientation(degrees: deg)
                applyOperationResult(opResult, status: &status, reason: &reason)
            } else {
                status = .rejected; reason = "Missing degrees parameter."
            }

        case .setMicrophone:
            if let micId = request.parameters["microphoneId"]?.stringValue {
                let opResult = camera.selectMicrophone(id: micId)
                applyOperationResult(opResult, status: &status, reason: &reason)
                if status != .rejected {
                    streamConfigLock.withLock { $0.lastAudioConfigKey = "" }
                }
            } else {
                status = .rejected; reason = "Missing microphoneId."
            }

        case .setRecording:
            if let start = request.parameters["recording"]?.boolValue {
                let opResult = await camera.toggleLocalRecording(start: start)
                applyOperationResult(opResult, status: &status, reason: &reason)
            } else {
                status = .rejected; reason = "Missing recording boolean parameter."
            }

        case .requestKeyframe:
            streamConfigLock.withLock { $0.lastVideoConfigKey = "" }
            encoder.requestKeyframe()
        }

        return sendAckAndSnapshot(commandId: request.commandId, status: status, reason: reason)
    }

    private func applyOperationResult(
        _ result: CameraOperationResult,
        status: inout CommandAckStatus,
        reason: inout String?
    ) {
        switch result {
        case .applied:
            status = .applied
        case .clamped(let msg):
            status = .clamped
            reason = msg
        case .rejected(let msg):
            status = .rejected
            reason = msg
        }
    }

    // MARK: - Internal Wiring

    private func wirePipelines() {
        let vtEncoder = encoder
        let server = transport
        let configLock = streamConfigLock

        camera.onVideoFrame = { frame in
            vtEncoder.encode(frame: frame)
        }

        camera.onStateChanged = { [weak self] in
            guard let self, self.remoteCommandDepth == 0 else { return }
            self.broadcastStateSnapshot(ackCommandId: nil)
        }

        camera.onAudioInputsChanged = { [weak self] in
            guard let self else { return }
            self.streamConfigLock.withLock { $0.lastAudioConfigKey = "" }
            if case .connected = self.connectionState {
                let manifest = CapabilityManifest.make()
                self.sendJSON(manifest, type: .capabilityManifest, urgent: true)
            }
        }

        camera.onErrorReport = { [weak self] report in
            self?.sendJSON(report, type: .errorReport, urgent: true)
        }

        encoder.setEncodedFrameHandler { unit in
            // Emit VideoConfig synchronously onto TransportServer's serial networkQueue
            // strictly BEFORE the keyframe packet so the client always receives config first.
            if unit.isKeyframe && unit.parameterSetsIncluded {
                let key = "\(unit.codec.stringValue)-\(unit.width)x\(unit.height)-\(Int(round(unit.fps)))-\(unit.parameterSetsBase64.joined(separator: ","))"
                let bitrateForConfig: Int? = configLock.withLock { state in
                    guard key != state.lastVideoConfigKey else { return nil }
                    state.lastVideoConfigKey = key
                    return state.targetBitrateKbps
                }
                if let bitrateKbps = bitrateForConfig {
                    let msg = VideoConfigMessage(
                        codec: unit.codec.stringValue,
                        width: unit.width,
                        height: unit.height,
                        fps: unit.fps,
                        bitrateKbps: bitrateKbps,
                        colorPrimaries: "bt709",
                        parameterSetsBase64: unit.parameterSetsBase64
                    )
                    if let configData = try? JSONEncoder().encode(msg) {
                        server.sendControlPacket(type: .videoConfig, payload: configData, urgent: true)
                    }
                }
            }

            var flags: VideoFrameFlags = []
            if unit.isKeyframe { flags.insert(.keyframe) }
            if unit.parameterSetsIncluded { flags.insert(.parameterSetsIncluded) }
            if unit.isDiscontinuity { flags.insert(.discontinuity) }
            let header = VideoFrameHeader(
                ptsMicroseconds: unit.ptsMicroseconds,
                durationMicroseconds: unit.durationMicroseconds,
                codec: unit.codec,
                frameFlags: flags,
                orientationDegrees: unit.orientationDegrees
            )
            var payload = Data(capacity: VideoFrameHeader.byteCount + unit.annexBData.count)
            payload.append(header.encode())
            payload.append(unit.annexBData)
            server.sendMediaPacket(type: .videoFrame, payload: payload, isKeyframe: unit.isKeyframe)
        }

        camera.audioEngine.setAudioFrameHandler { frame in
            // Emit AudioConfig synchronously BEFORE the first audio frame (and on any format change).
            let audioKey = "\(Int(round(frame.sampleRate)))-\(frame.channels)"
            let shouldSendConfig: Bool = configLock.withLock { state in
                guard audioKey != state.lastAudioConfigKey else { return false }
                state.lastAudioConfigKey = audioKey
                return true
            }
            if shouldSendConfig {
                let msg = AudioConfigMessage(
                    sampleRate: frame.sampleRate,
                    channels: frame.channels,
                    codec: "pcm_f32le",
                    bitsPerSample: 32
                )
                if let configData = try? JSONEncoder().encode(msg) {
                    server.sendControlPacket(type: .audioConfig, payload: configData, urgent: true)
                }
            }

            let header = AudioFrameHeader(
                ptsMicroseconds: frame.ptsMicroseconds,
                sampleCount: UInt16(min(frame.sampleCount, Int(UInt16.max))),
                channels: UInt8(min(frame.channels, Int(UInt8.max))),
                codec: .pcmF32LE
            )
            var payload = Data(capacity: AudioFrameHeader.byteCount + frame.pcmFloat32Interleaved.count)
            payload.append(header.encode())
            payload.append(frame.pcmFloat32Interleaved)
            server.sendMediaPacket(type: .audioFrame, payload: payload, isKeyframe: false)
        }

        transport.setHandlers(
            onStateChange: { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleTransportStateChange(state)
                }
            },
            onPacketReceived: { [weak self] packet in
                Task { @MainActor [weak self] in
                    await self?.handleIncomingPacket(packet)
                }
            },
            onBackpressureKeyframeNeeded: {
                vtEncoder.requestKeyframe()
            }
        )
    }

    private func handleTransportStateChange(_ state: TransportConnectionState) {
        connectionState = state
        switch state {
        case .connected(let peer, let kind):
            peerName = peer
            transportKind = kind
            streamConfigLock.withLock { state in
                state.lastAudioConfigKey = ""
                state.lastVideoConfigKey = ""
            }
            sendHandshakeBundle()
            encoder.requestKeyframe()
        case .listening:
            peerName = "Waiting for Studio"
            transportKind = "Listening"
        case .stopped:
            peerName = "Offline"
            transportKind = "Stopped"
        case .failed(let msg):
            peerName = "Error: \(msg)"
            transportKind = "Error"
        }
    }

    private func sendHandshakeBundle() {
        let hello = HelloMessage(
            appName: "Gem Camera iOS",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            osVersion: UIDevice.current.systemVersion,
            deviceModel: UIDevice.current.model,
            deviceName: UIDevice.current.name
        )
        sendJSON(hello, type: .hello, urgent: true)

        let manifest = CapabilityManifest.make()
        sendJSON(manifest, type: .capabilityManifest, urgent: true)
        broadcastStateSnapshot(ackCommandId: nil)
    }

    private func handleIncomingPacket(_ packet: GemPacket) async {
        switch packet.header.packetType {
        case .hello:
            if let hello = try? jsonDecoder.decode(HelloMessage.self, from: packet.payload) {
                peerName = "\(hello.appName) (\(hello.deviceName))"
            }

        case .commandRequest:
            do {
                let req = try jsonDecoder.decode(CommandRequest.self, from: packet.payload)
                _ = await handleCommandRequest(req)
            } catch {
                let errReport = ErrorReportMessage(
                    code: "BAD_COMMAND_JSON",
                    severity: "warning",
                    message: error.localizedDescription,
                    recoverable: true
                )
                sendJSON(errReport, type: .errorReport, urgent: true)
            }

        case .heartbeatPing:
            transport.sendControlPacket(type: .heartbeatPong, payload: packet.payload, urgent: true)

        default:
            break
        }
    }

    private func sendAckAndSnapshot(commandId: String, status: CommandAckStatus, reason: String?) -> CommandAck {
        stateRevision &+= 1
        let rev = stateRevision
        let ack = CommandAck(commandId: commandId, status: status, reason: reason, newRevision: rev)
        sendJSON(ack, type: .commandAck, urgent: true)
        sendStateSnapshot(revision: rev, ackCommandId: commandId)
        return ack
    }

    public func broadcastStateSnapshot(ackCommandId: String?) {
        stateRevision &+= 1
        sendStateSnapshot(revision: stateRevision, ackCommandId: ackCommandId)
    }

    private func sendStateSnapshot(revision: UInt64, ackCommandId: String?) {
        let base = camera.makeStateSnapshot(revision: revision, ackCommandId: ackCommandId)
        let synced = StateSnapshot(
            stateRevision: base.stateRevision,
            ackCommandId: base.ackCommandId,
            cameraId: base.cameraId,
            captureMode: base.captureMode,
            width: base.width,
            height: base.height,
            fps: base.fps,
            codec: selectedCodec.stringValue,
            bitrateKbps: targetBitrateKbps,
            zoomFactor: base.zoomFactor,
            focusMode: base.focusMode,
            lensPosition: base.lensPosition,
            exposureMode: base.exposureMode,
            iso: base.iso,
            exposureDurationSeconds: base.exposureDurationSeconds,
            exposureBias: base.exposureBias,
            whiteBalanceMode: base.whiteBalanceMode,
            temperatureKelvin: base.temperatureKelvin,
            tint: base.tint,
            physicalLensAperture: base.physicalLensAperture,
            simulatedAperture: base.simulatedAperture,
            isSimulatedApertureSupported: base.isSimulatedApertureSupported,
            stabilizationMode: base.stabilizationMode,
            torchEnabled: base.torchEnabled,
            torchLevel: base.torchLevel,
            orientationDegrees: base.orientationDegrees,
            microphoneId: base.microphoneId,
            isAudioAttached: base.isAudioAttached,
            audioErrorMessage: base.audioErrorMessage,
            isRecordingLocal: base.isRecordingLocal,
            isCinematicMetadataRecording: base.isCinematicMetadataRecording,
            warningMessage: base.warningMessage
        )
        sendJSON(synced, type: .stateSnapshot, urgent: true)
    }

    private func startTelemetryBroadcast() {
        telemetryTimer?.invalidate()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let kbps = self.encoder.measuredBitrateKbps
                self.measuredBitrateKbps = kbps

                guard case .connected = self.connectionState else { return }
                let levels = self.camera.audioLevels
                let msg = TelemetryMessage(
                    batteryLevel: max(0, UIDevice.current.batteryLevel),
                    thermalState: self.camera.thermalStateName,
                    actualFps: self.camera.actualMeasuredFPS,
                    encodedBitrateKbps: kbps,
                    droppedFrames: self.camera.droppedVideoFrames &+ self.encoder.droppedFrames &+ self.transport.mediaQueueMetrics.droppedFrames,
                    leftRmsDbfs: levels.leftRmsDbfs,
                    leftPeakDbfs: levels.leftPeakDbfs,
                    rightRmsDbfs: levels.rightRmsDbfs,
                    rightPeakDbfs: levels.rightPeakDbfs,
                    transportKind: self.transportKind
                )
                self.sendJSON(msg, type: .telemetry, urgent: false)
            }
        }
    }

    private func sendJSON<T: Encodable>(_ value: T, type: GemPacketType, urgent: Bool) {
        guard let data = try? jsonEncoder.encode(value) else { return }
        transport.sendControlPacket(type: type, payload: data, urgent: urgent)
    }
}
