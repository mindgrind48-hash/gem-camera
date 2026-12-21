import AVFoundation
import Combine
import Foundation
import UIKit
import os

public enum CameraEngineError: LocalizedError, Sendable {
    case noCamera
    case permissionDenied(String)
    case configuration(String)
    case unsupportedMode(String)

    public var errorDescription: String? {
        switch self {
        case .noCamera: return "No compatible camera was found."
        case .permissionDenied(let msg): return msg
        case .configuration(let msg): return msg
        case .unsupportedMode(let msg): return msg
        }
    }
}

public struct RawVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let pts: CMTime
    public let duration: CMTime
    public let orientationDegrees: UInt16
}

public struct RawDepthFrame: @unchecked Sendable {
    public let depthMap: CVPixelBuffer
    public let ptsMicroseconds: Int64
    public let accuracy: String
}

/// Abstract session interface allowing transactional camera-input switching to be
/// thoroughly verified in unit tests (including rollback on `canAddInput` failure).
public protocol CaptureInputSession: AnyObject {
    associatedtype InputToken
    func beginConfiguration()
    func commitConfiguration()
    func containsInput(_ input: InputToken) -> Bool
    func canAdd(_ input: InputToken) -> Bool
    func add(_ input: InputToken)
    func remove(_ input: InputToken)
}

public enum CameraSwitchError: Error, Equatable, LocalizedError {
    case cannotAddNewInput(restoredPrevious: Bool)

    public var errorDescription: String? {
        switch self {
        case .cannotAddNewInput(let restored):
            return restored
                ? "Unable to attach the requested camera input; restored the previous working camera."
                : "Unable to attach the requested camera input."
        }
    }
}

/// Atomic camera-input swapper that guarantees restoration of `previousInput` if `newInput` is rejected.
public enum CameraSwitchTransaction {
    @discardableResult
    public static func swapInput<Session: CaptureInputSession>(
        in session: Session,
        previousInput: Session.InputToken?,
        newInput: Session.InputToken,
        beforeCommit: () -> Void = {}
    ) throws -> Session.InputToken {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let hadPrevious = previousInput.map { session.containsInput($0) } ?? false
        if let prev = previousInput, hadPrevious {
            session.remove(prev)
        }

        guard session.canAdd(newInput) else {
            var restored = false
            if let prev = previousInput, hadPrevious, session.canAdd(prev) {
                session.add(prev)
                restored = true
            }
            throw CameraSwitchError.cannotAddNewInput(restoredPrevious: restored)
        }

        session.add(newInput)
        beforeCommit()
        return newInput
    }
}

private final class AVCaptureSessionInputAdapter: CaptureInputSession {
    typealias InputToken = AVCaptureDeviceInput
    private let session: AVCaptureSession

    init(session: AVCaptureSession) {
        self.session = session
    }

    func beginConfiguration() { session.beginConfiguration() }
    func commitConfiguration() { session.commitConfiguration() }
    func containsInput(_ input: AVCaptureDeviceInput) -> Bool { session.inputs.contains(input) }
    func canAdd(_ input: AVCaptureDeviceInput) -> Bool { session.canAddInput(input) }
    func add(_ input: AVCaptureDeviceInput) { session.addInput(input) }
    func remove(_ input: AVCaptureDeviceInput) { session.removeInput(input) }
}

/// Thread-safe, production AVFoundation capture engine.
/// All AVCaptureSession mutations and start/stop calls execute strictly on `sessionQueue`.
@MainActor
public final class CameraEngine: ObservableObject {
    public var session: AVCaptureSession { stateBox.session }
    public let audioEngine = AudioCaptureEngine()
    public let localRecorder = LocalMovieRecorder()

    // Published UI & sync state
    @Published public private(set) var isRunning = false
    @Published public private(set) var statusText = "Initializing"
    @Published public private(set) var warningBanner: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var thermalStateName = "nominal"

    @Published public private(set) var isAudioAttached: Bool = false
    @Published public private(set) var audioErrorMessage: String?

    @Published public private(set) var availableCameras: [CameraCapability] = []
    @Published public private(set) var availableAudioInputs: [AudioInputCapability] = []
    @Published public private(set) var activeCameraId: String = ""
    @Published public private(set) var activeCameraName: String = ""
    @Published public private(set) var activeCameraPosition: String = "back"
    @Published public private(set) var physicalLensAperture: Float = 1.78

    @Published public private(set) var captureMode: CaptureMode = .standard
    @Published public private(set) var availableResolutions: [VideoResolution] = []
    @Published public private(set) var selectedResolution = VideoResolution(width: 1920, height: 1080)
    @Published public private(set) var availableFrameRates: [Int] = [30]
    @Published public private(set) var selectedFPS: Int = 30

    @Published public private(set) var zoomFactor: Double = 1.0
    @Published public private(set) var zoomRange: ClosedRange<Double> = 1.0...6.0
    @Published public private(set) var switchOverZoomFactors: [Double] = []

    @Published public private(set) var focusMode: String = "continuousAuto"
    @Published public private(set) var lensPosition: Float = 0.5
    @Published public private(set) var supportsManualFocus: Bool = true

    @Published public private(set) var exposureMode: String = "continuousAuto"
    @Published public private(set) var iso: Float = 100
    @Published public private(set) var isoRange: ClosedRange<Float> = 50...1600
    @Published public private(set) var exposureDurationSeconds: Double = 1.0 / 60.0
    @Published public private(set) var exposureDurationRange: ClosedRange<Double> = (1.0 / 8000.0)...(1.0 / 15.0)
    @Published public private(set) var exposureBias: Float = 0.0

    @Published public private(set) var whiteBalanceMode: String = "continuousAuto"
    @Published public private(set) var temperatureKelvin: Float = 5200
    @Published public private(set) var tint: Float = 0

    @Published public private(set) var simulatedAperture: Float? = nil
    @Published public private(set) var simulatedApertureRange: ClosedRange<Float>? = nil
    @Published public private(set) var isSimulatedApertureSupported: Bool = false

    @Published public private(set) var stabilizationMode: String = "standard"
    @Published public private(set) var availableStabilizationModes: [String] = ["off", "standard"]

    @Published public private(set) var hasTorch: Bool = false
    @Published public private(set) var torchEnabled: Bool = false
    @Published public private(set) var torchLevel: Float = 0.5

    @Published public private(set) var orientationDegrees: Int = 90
    @Published public private(set) var activeMicrophoneId: String = ""
    @Published public private(set) var isRecordingLocal: Bool = false
    @Published public private(set) var isCinematicMetadataRecording: Bool = false

    @Published public private(set) var actualMeasuredFPS: Double = 0
    @Published public private(set) var droppedVideoFrames: UInt64 = 0
    @Published public private(set) var audioLevels: AudioLevelSnapshot = .silent

    public var onVideoFrame: (@Sendable (RawVideoFrame) -> Void)? {
        get { sampleBridge.videoHandler }
        set { sampleBridge.videoHandler = newValue }
    }

    public var onDepthFrame: (@Sendable (RawDepthFrame) -> Void)? {
        get { sampleBridge.depthHandler }
        set { sampleBridge.depthHandler = newValue }
    }

    public var onStateChanged: (() -> Void)?
    public var onErrorReport: ((ErrorReportMessage) -> Void)?

    // Dedicated serial queues
    private nonisolated let sessionQueue = DispatchQueue(label: "com.gemcamera.session", qos: .userInitiated)
    private nonisolated let videoOutputQueue = DispatchQueue(label: "com.gemcamera.videoOutput", qos: .userInteractive)
    private nonisolated let depthOutputQueue = DispatchQueue(label: "com.gemcamera.depthOutput", qos: .userInitiated)

    // Session-queue-owned capture objects
    private nonisolated let stateBox = SessionStateBox()
    private nonisolated let sampleBridge = SampleBufferBridge()

    private var audioPermissionGranted = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var meteringTimer: Timer?

    public init() {
        setupNotifications()
        startTelemetryTimer()
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        meteringTimer?.invalidate()
    }

    // MARK: - Lifecycle & Permissions

    public func requestPermissionsAndStart() async {
        let videoGranted = await AVCaptureDevice.requestAccess(for: .video)
        let audioGranted = await AVCaptureDevice.requestAccess(for: .audio)
        audioPermissionGranted = audioGranted

        guard videoGranted else {
            fail("Camera permission denied. Enable Camera access in iOS Settings.", code: "CAMERA_PERMISSION_DENIED", recoverable: false)
            return
        }

        if audioGranted {
            do {
                try audioEngine.configureAudioSession()
                audioErrorMessage = nil
            } catch {
                let msg = "Audio session configuration failed: \(error.localizedDescription)"
                audioErrorMessage = msg
                warningBanner = msg
                onErrorReport?(ErrorReportMessage(code: "AUDIO_SESSION_FAILED", severity: "warning", message: msg, recoverable: true))
            }
        } else {
            let msg = "Microphone permission denied — operating in video-only mode."
            audioErrorMessage = msg
            warningBanner = msg
            isAudioAttached = false
            onErrorReport?(ErrorReportMessage(code: "MIC_PERMISSION_DENIED", severity: "warning", message: msg, recoverable: true))
        }

        let manifest = CapabilityManifest.make()
        availableCameras = manifest.cameras
        availableAudioInputs = manifest.audioInputs
        activeMicrophoneId = manifest.audioInputs.first?.id ?? ""

        let preferredCameraId = manifest.cameras.first(where: { $0.deviceType == AVCaptureDevice.DeviceType.builtInTripleCamera.rawValue })?.id
            ?? manifest.cameras.first(where: { $0.position == "back" })?.id
            ?? manifest.cameras.first?.id

        guard let initialCameraId = preferredCameraId else {
            fail("No compatible camera device detected.", code: "NO_CAMERA", recoverable: false)
            return
        }

        await configureCamera(
            cameraId: initialCameraId,
            mode: .standard,
            resolution: VideoResolution(width: 1920, height: 1080),
            fps: 30,
            attachAudio: audioGranted
        )

        await startSessionRunning()
        updateLiveStatusText()
    }

    public func stopSession() async {
        let box = stateBox
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                if box.session.isRunning {
                    box.session.stopRunning()
                }
                continuation.resume()
            }
        }
        isRunning = false
        statusText = "Stopped"
    }

    private func startSessionRunning() async {
        let box = stateBox
        let running: Bool = await withCheckedContinuation { continuation in
            sessionQueue.async {
                if !box.session.isRunning {
                    box.session.startRunning()
                }
                continuation.resume(returning: box.session.isRunning)
            }
        }
        isRunning = running
    }

    private func updateLiveStatusText() {
        guard isRunning else { return }
        if isAudioAttached {
            statusText = "Live Ready"
        } else if !audioPermissionGranted {
            statusText = "Live · Video Only (Mic Denied)"
        } else {
            statusText = "Live · Video Only (Mic Error)"
        }
    }

    // MARK: - Camera, Mode, Resolution & FPS Selection

    public func selectCamera(id: String) async {
        await configureCamera(
            cameraId: id,
            mode: captureMode,
            resolution: selectedResolution,
            fps: selectedFPS,
            attachAudio: audioPermissionGranted
        )
    }

    public func setCaptureMode(_ newMode: CaptureMode) async {
        guard !activeCameraId.isEmpty else { return }
        await configureCamera(
            cameraId: activeCameraId,
            mode: newMode,
            resolution: selectedResolution,
            fps: selectedFPS,
            attachAudio: audioPermissionGranted
        )
    }

    public func setFormat(resolution: VideoResolution, fps: Int) async {
        guard !activeCameraId.isEmpty else { return }
        await configureCamera(
            cameraId: activeCameraId,
            mode: captureMode,
            resolution: resolution,
            fps: fps,
            attachAudio: audioPermissionGranted
        )
    }

    public func setFrameRate(_ fps: Int) async {
        await setFormat(resolution: selectedResolution, fps: fps)
    }

    private func configureCamera(
        cameraId: String,
        mode: CaptureMode,
        resolution: VideoResolution?,
        fps: Int,
        attachAudio: Bool
    ) async {
        let box = stateBox
        let bridge = sampleBridge
        let vQueue = videoOutputQueue
        let dQueue = depthOutputQueue
        let audio = audioEngine
        let recorder = localRecorder
        let currentStab = stabilizationMode
        let currentOrientation = orientationDegrees

        struct AppliedHardwareSnapshot: Sendable {
            let cameraId: String
            let cameraName: String
            let position: String
            let physicalAperture: Float
            let mode: CaptureMode
            let resolution: VideoResolution
            let fps: Int
            let availableResolutions: [VideoResolution]
            let availableFrameRates: [Int]
            let zoomRange: ClosedRange<Double>
            let zoomFactor: Double
            let switchOvers: [Double]
            let isoRange: ClosedRange<Float>
            let iso: Float
            let durationRange: ClosedRange<Double>
            let durationSeconds: Double
            let hasTorch: Bool
            let supportsManualFocus: Bool
            let stabilizationModes: [String]
            let appliedStabilization: String
            let simulatedApertureSupported: Bool
            let simulatedAperture: Float?
            let simulatedApertureRange: ClosedRange<Float>?
            let cinematicMetadataSupported: Bool
            let isAudioAttached: Bool
            let audioError: String?
            let warning: String?
        }

        let result: Result<AppliedHardwareSnapshot, Error> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                do {
                    guard let device = AVCaptureDevice(uniqueID: cameraId) else {
                        throw CameraEngineError.noCamera
                    }

                    // Configure outputs idempotently.
                    box.videoOutput.alwaysDiscardsLateVideoFrames = true
                    box.videoOutput.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                    ]
                    box.videoOutput.setSampleBufferDelegate(bridge, queue: vQueue)
                    box.depthOutput.isFilteringEnabled = true
                    box.depthOutput.setDelegate(bridge, callbackQueue: dQueue)

                    // Snapshot previous camera input + device format so a failed switch rolls back completely.
                    let previousInput = box.videoInput
                    let previousDevice = previousInput?.device
                    let previousFormat = previousDevice?.activeFormat
                    let previousMinDur = previousDevice?.activeVideoMinFrameDuration
                    let previousMaxDur = previousDevice?.activeVideoMaxFrameDuration
                    let previousDepthFmt = previousDevice?.activeDepthDataFormat

                    var audioAttachError: String?
                    let activeInput: AVCaptureDeviceInput
                    let switchedCamera: Bool

                    if let existing = previousInput, existing.device.uniqueID == device.uniqueID {
                        activeInput = existing
                        switchedCamera = false
                        // If audio is requested and not yet attached, attempt attachment and capture error explicitly.
                        if attachAudio && !audio.isAttached {
                            box.session.beginConfiguration()
                            do {
                                try audio.attach(to: box.session)
                            } catch {
                                audioAttachError = "Microphone attachment failed (continuing video-only): \(error.localizedDescription)"
                            }
                            box.session.commitConfiguration()
                        }
                    } else {
                        let newInput = try AVCaptureDeviceInput(device: device)
                        let adapter = AVCaptureSessionInputAdapter(session: box.session)

                        // Transactional swap: restores previousInput automatically if canAddInput(newInput) fails.
                        do {
                            activeInput = try CameraSwitchTransaction.swapInput(
                                in: adapter,
                                previousInput: previousInput,
                                newInput: newInput
                            ) {
                                if attachAudio {
                                    do {
                                        try audio.attach(to: box.session)
                                    } catch {
                                        audioAttachError = "Microphone attachment failed (continuing video-only): \(error.localizedDescription)"
                                    }
                                }
                                recorder.attach(to: box.session)
                            }
                        } catch let switchErr as CameraSwitchError {
                            throw CameraEngineError.configuration(switchErr.localizedDescription)
                        }

                        box.videoInput = activeInput
                        switchedCamera = true
                    }

                    // Run atomic mode/format transition; if this throws after switching cameras, roll back the camera swap.
                    let transition: CaptureModeTransitionResult
                    do {
                        transition = try box.modeMachine.applyConfiguration(
                            requestedMode: mode,
                            requestedResolution: resolution,
                            requestedFPS: fps,
                            session: box.session,
                            videoInput: activeInput,
                            videoDataOutput: box.videoOutput,
                            depthOutput: box.depthOutput,
                            movieOutput: recorder.movieOutput
                        )
                    } catch {
                        if switchedCamera, let prev = previousInput {
                            box.session.beginConfiguration()
                            if box.session.inputs.contains(activeInput) {
                                box.session.removeInput(activeInput)
                            }
                            if box.session.canAddInput(prev) {
                                box.session.addInput(prev)
                                box.videoInput = prev
                                if let prevDev = previousDevice,
                                   let prevFmt = previousFormat,
                                   (try? prevDev.lockForConfiguration()) != nil {
                                    defer { prevDev.unlockForConfiguration() }
                                    prevDev.activeFormat = prevFmt
                                    if let minD = previousMinDur { prevDev.activeVideoMinFrameDuration = minD }
                                    if let maxD = previousMaxDur { prevDev.activeVideoMaxFrameDuration = maxD }
                                    if let prevDepth = previousDepthFmt,
                                       prevFmt.supportedDepthDataFormats.contains(prevDepth) {
                                        prevDev.activeDepthDataFormat = prevDepth
                                    }
                                }
                            }
                            box.session.commitConfiguration()
                        }
                        throw error
                    }

                    // Apply stabilization, orientation & mirroring cleanly on the active video connection.
                    let supportedStab = FormatValidator.supportedStabilizationModes(for: device.activeFormat)
                    let appliedStab = supportedStab.contains(currentStab) ? currentStab : (supportedStab.contains("standard") ? "standard" : "off")
                    if let videoConn = box.videoOutput.connection(with: .video) {
                        videoConn.preferredVideoStabilizationMode = FormatValidator.stabilizationMode(from: appliedStab)
                        if videoConn.isVideoRotationAngleSupported(CGFloat(currentOrientation)) {
                            videoConn.videoRotationAngle = CGFloat(currentOrientation)
                        }
                        if videoConn.isVideoMirroringSupported {
                            videoConn.isVideoMirrored = (device.position == .front)
                        }
                    }
                    bridge.setOrientationDegrees(UInt16(currentOrientation))

                    let minZoom = Double(device.minAvailableVideoZoomFactor)
                    let maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 15.0))
                    let currentZoom = min(max(Double(device.videoZoomFactor), minZoom), maxZoom)
                    let format = device.activeFormat
                    let minDur = max(1.0 / 16000.0, CMTimeGetSeconds(format.minExposureDuration))
                    let maxDur = min(1.0 / Double(max(1, transition.appliedFPS)), CMTimeGetSeconds(format.maxExposureDuration))

                    let bounds = FormatValidator.simulatedApertureBounds(for: format)
                    var simSupported = false
                    var simCurrent: Float? = nil
                    var simRange: ClosedRange<Float>? = nil
                    if #available(iOS 26.0, *), transition.appliedMode == .cinematic,
                       activeInput.isCinematicVideoCaptureEnabled,
                       let lo = bounds.min, let hi = bounds.max {
                        simSupported = true
                        simRange = lo...hi
                        simCurrent = activeInput.simulatedAperture
                    }

                    let combinedWarning = [transition.warningMessage, audioAttachError]
                        .compactMap { $0 }
                        .joined(separator: " ")

                    let snapshot = AppliedHardwareSnapshot(
                        cameraId: device.uniqueID,
                        cameraName: device.localizedName,
                        position: device.position == .front ? "front" : "back",
                        physicalAperture: device.lensAperture,
                        mode: transition.appliedMode,
                        resolution: transition.appliedResolution,
                        fps: transition.appliedFPS,
                        availableResolutions: FormatValidator.availableResolutions(for: device, mode: transition.appliedMode),
                        availableFrameRates: FormatValidator.availableFrameRates(for: device, mode: transition.appliedMode, resolution: transition.appliedResolution),
                        zoomRange: minZoom...max(minZoom + 0.1, maxZoom),
                        zoomFactor: currentZoom,
                        switchOvers: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
                        isoRange: format.minISO...max(format.minISO + 1, format.maxISO),
                        iso: device.iso,
                        durationRange: minDur...max(minDur * 1.1, maxDur),
                        durationSeconds: CMTimeGetSeconds(device.exposureDuration),
                        hasTorch: device.hasTorch,
                        supportsManualFocus: device.isLockingFocusWithCustomLensPositionSupported,
                        stabilizationModes: supportedStab,
                        appliedStabilization: appliedStab,
                        simulatedApertureSupported: simSupported,
                        simulatedAperture: simCurrent,
                        simulatedApertureRange: simRange,
                        cinematicMetadataSupported: transition.isCinematicMetadataSupported,
                        isAudioAttached: audio.isAttached,
                        audioError: audioAttachError,
                        warning: combinedWarning.isEmpty ? nil : combinedWarning
                    )
                    continuation.resume(returning: .success(snapshot))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        switch result {
        case .success(let s):
            activeCameraId = s.cameraId
            activeCameraName = s.cameraName
            activeCameraPosition = s.position
            physicalLensAperture = s.physicalAperture
            captureMode = s.mode
            selectedResolution = s.resolution
            selectedFPS = s.fps
            availableResolutions = s.availableResolutions
            availableFrameRates = s.availableFrameRates
            zoomRange = s.zoomRange
            zoomFactor = s.zoomFactor
            switchOverZoomFactors = s.switchOvers
            isoRange = s.isoRange
            iso = s.iso
            exposureDurationRange = s.durationRange
            exposureDurationSeconds = s.durationSeconds
            hasTorch = s.hasTorch
            if !s.hasTorch { torchEnabled = false }
            supportsManualFocus = s.supportsManualFocus
            availableStabilizationModes = s.stabilizationModes
            stabilizationMode = s.appliedStabilization
            isSimulatedApertureSupported = s.simulatedApertureSupported
            simulatedAperture = s.simulatedAperture
            simulatedApertureRange = s.simulatedApertureRange
            isCinematicMetadataRecording = s.cinematicMetadataSupported
            isAudioAttached = s.isAudioAttached
            if let audioErr = s.audioError {
                audioErrorMessage = audioErr
                onErrorReport?(ErrorReportMessage(
                    code: "AUDIO_ATTACH_FAILED",
                    severity: "warning",
                    message: audioErr,
                    recoverable: true
                ))
            } else if s.isAudioAttached {
                audioErrorMessage = nil
            }
            warningBanner = s.warning ?? (audioPermissionGranted ? nil : audioErrorMessage)
            lastError = nil
            updateLiveStatusText()
            onStateChanged?()

        case .failure(let error):
            fail(error.localizedDescription, code: "CAMERA_CONFIG_FAILED", recoverable: true)
        }
    }

    // MARK: - Live Pro Camera Controls (Safe Clamping on Session Queue)

    public func setZoom(_ value: Double) {
        let clamped = min(max(value, zoomRange.lowerBound), zoomRange.upperBound)
        zoomFactor = clamped
        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let safe = CGFloat(min(max(clamped, Double(device.minAvailableVideoZoomFactor)), Double(device.maxAvailableVideoZoomFactor)))
                device.videoZoomFactor = safe
            } catch {}
        }
        onStateChanged?()
    }

    public func setFocus(mode: String, lensPosition: Float? = nil, pointOfInterest: CGPoint? = nil) {
        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if let poi = pointOfInterest, device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = poi
                }
                if mode == "locked", let pos = lensPosition, device.isLockingFocusWithCustomLensPositionSupported {
                    let clamped = min(max(pos, 0.0), 1.0)
                    device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            } catch {}
        }
        focusMode = mode
        if let pos = lensPosition {
            self.lensPosition = min(max(pos, 0.0), 1.0)
        }
        onStateChanged?()
    }

    public func setExposure(mode: String, iso: Float? = nil, durationSeconds: Double? = nil, bias: Float? = nil, pointOfInterest: CGPoint? = nil) {
        let clampedISO = iso.map { min(max($0, isoRange.lowerBound), isoRange.upperBound) }
        let clampedDur = durationSeconds.map { min(max($0, exposureDurationRange.lowerBound), exposureDurationRange.upperBound) }
        let clampedBias = bias.map { min(max($0, -4.0), 4.0) }

        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if let poi = pointOfInterest, device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = poi
                }
                if mode == "custom", device.isExposureModeSupported(.custom) {
                    let targetISO = clampedISO ?? device.iso
                    let safeISO = min(max(targetISO, device.activeFormat.minISO), device.activeFormat.maxISO)
                    let targetSec = clampedDur ?? CMTimeGetSeconds(device.exposureDuration)
                    let minSec = CMTimeGetSeconds(device.activeFormat.minExposureDuration)
                    let maxSec = min(CMTimeGetSeconds(device.activeFormat.maxExposureDuration), CMTimeGetSeconds(device.activeVideoMaxFrameDuration))
                    let safeSec = min(max(targetSec, minSec), max(minSec, maxSec))
                    let durationTime = CMTime(seconds: safeSec, preferredTimescale: 1_000_000)
                    device.setExposureModeCustom(duration: durationTime, iso: safeISO, completionHandler: nil)
                } else if mode == "locked", device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                    if let b = clampedBias {
                        let safeBias = min(max(b, device.minExposureTargetBias), device.maxExposureTargetBias)
                        device.setExposureTargetBias(safeBias, completionHandler: nil)
                    }
                }
            } catch {}
        }

        exposureMode = mode
        if let v = clampedISO { self.iso = v }
        if let d = clampedDur { self.exposureDurationSeconds = d }
        if let b = clampedBias { self.exposureBias = b }
        onStateChanged?()
    }

    public func setWhiteBalance(mode: String, temperatureKelvin: Float? = nil, tint: Float? = nil) {
        let clampedTemp = min(max(temperatureKelvin ?? self.temperatureKelvin, 2500), 10000)
        let clampedTint = min(max(tint ?? self.tint, -150), 150)

        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if mode == "locked", device.isWhiteBalanceModeSupported(.locked) {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: clampedTemp,
                        tint: clampedTint
                    )
                    var gains = device.deviceWhiteBalanceGains(for: tempTint)
                    let maxGain = device.maxWhiteBalanceGain
                    gains.redGain = min(max(gains.redGain, 1.0), maxGain)
                    gains.greenGain = min(max(gains.greenGain, 1.0), maxGain)
                    gains.blueGain = min(max(gains.blueGain, 1.0), maxGain)
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            } catch {}
        }

        whiteBalanceMode = mode
        self.temperatureKelvin = clampedTemp
        self.tint = clampedTint
        onStateChanged?()
    }

    public func setSimulatedAperture(_ value: Float) {
        guard isSimulatedApertureSupported, let range = simulatedApertureRange else {
            warningBanner = "Simulated Aperture is only adjustable while Cinematic mode is active."
            return
        }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        simulatedAperture = clamped
        let box = stateBox
        sessionQueue.async {
            if #available(iOS 26.0, *), let input = box.videoInput, input.isCinematicVideoCaptureEnabled {
                input.simulatedAperture = clamped
            }
        }
        onStateChanged?()
    }

    public func setStabilization(_ mode: String) {
        guard availableStabilizationModes.contains(mode) else { return }
        stabilizationMode = mode
        let box = stateBox
        sessionQueue.async {
            if let conn = box.videoOutput.connection(with: .video) {
                conn.preferredVideoStabilizationMode = FormatValidator.stabilizationMode(from: mode)
            }
        }
        onStateChanged?()
    }

    public func setTorch(enabled: Bool, level: Float? = nil) {
        guard hasTorch else {
            torchEnabled = false
            warningBanner = "Torch is unavailable on the selected camera."
            return
        }
        let clampedLevel = min(max(level ?? torchLevel, 0.05), 1.0)
        torchEnabled = enabled
        torchLevel = clampedLevel
        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device, device.hasTorch, device.isTorchAvailable else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if enabled {
                    try device.setTorchModeOn(level: clampedLevel)
                } else {
                    device.torchMode = .off
                }
            } catch {}
        }
        onStateChanged?()
    }

    public func setOrientation(degrees: Int) {
        let valid = [0, 90, 180, 270].contains(degrees) ? degrees : 90
        orientationDegrees = valid
        let box = stateBox
        let bridge = sampleBridge
        sessionQueue.async {
            if let conn = box.videoOutput.connection(with: .video),
               conn.isVideoRotationAngleSupported(CGFloat(valid)) {
                conn.videoRotationAngle = CGFloat(valid)
            }
            bridge.setOrientationDegrees(UInt16(valid))
        }
        onStateChanged?()
    }

    public func selectMicrophone(id: String) {
        do {
            try audioEngine.selectMicrophone(id: id)
            activeMicrophoneId = id
            audioErrorMessage = nil
            onStateChanged?()
        } catch {
            let msg = error.localizedDescription
            audioErrorMessage = msg
            warningBanner = msg
            onErrorReport?(ErrorReportMessage(code: "MIC_SELECT_FAILED", severity: "warning", message: msg, recoverable: true))
            onStateChanged?()
        }
    }

    public func toggleLocalRecording(start: Bool) {
        let recorder = localRecorder
        let orientation = orientationDegrees
        sessionQueue.async {
            if start {
                recorder.startRecording(orientationDegrees: orientation) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isRecordingLocal = false
                        if case .failure(let err) = result {
                            self.warningBanner = "Recording error: \(err.localizedDescription)"
                            self.onErrorReport?(ErrorReportMessage(code: "LOCAL_RECORDING_FAILED", severity: "warning", message: err.localizedDescription, recoverable: true))
                        } else {
                            self.statusText = "Saved recording"
                        }
                        self.onStateChanged?()
                    }
                }
                Task { @MainActor [weak self] in
                    self?.isRecordingLocal = true
                    self?.onStateChanged?()
                }
            } else {
                recorder.stopRecording()
            }
        }
    }

    public func makeStateSnapshot(revision: UInt64, ackCommandId: String? = nil) -> StateSnapshot {
        StateSnapshot(
            stateRevision: revision,
            ackCommandId: ackCommandId,
            cameraId: activeCameraId,
            captureMode: captureMode.rawValue,
            width: selectedResolution.width,
            height: selectedResolution.height,
            fps: selectedFPS,
            codec: "hevc",
            bitrateKbps: 20_000,
            zoomFactor: zoomFactor,
            focusMode: focusMode,
            lensPosition: lensPosition,
            exposureMode: exposureMode,
            iso: iso,
            exposureDurationSeconds: exposureDurationSeconds,
            exposureBias: exposureBias,
            whiteBalanceMode: whiteBalanceMode,
            temperatureKelvin: temperatureKelvin,
            tint: tint,
            physicalLensAperture: physicalLensAperture,
            simulatedAperture: simulatedAperture,
            isSimulatedApertureSupported: isSimulatedApertureSupported,
            stabilizationMode: stabilizationMode,
            torchEnabled: torchEnabled,
            torchLevel: torchLevel,
            orientationDegrees: orientationDegrees,
            microphoneId: activeMicrophoneId,
            isAudioAttached: isAudioAttached,
            audioErrorMessage: audioErrorMessage,
            isRecordingLocal: isRecordingLocal,
            isCinematicMetadataRecording: isCinematicMetadataRecording,
            warningMessage: warningBanner
        )
    }

    // MARK: - Interruption, Runtime Error & Thermal Observers

    private func setupNotifications() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.statusText = "Interrupted"
                let msg = "Capture session interrupted (code \(reasonRaw)). Will resume automatically."
                self.warningBanner = msg
                self.onErrorReport?(ErrorReportMessage(code: "SESSION_INTERRUPTED", severity: "warning", message: msg, recoverable: true))
                self.onStateChanged?()
            }
        })

        observers.append(nc.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.warningBanner = self.audioErrorMessage
                await self.startSessionRunning()
                self.updateLiveStatusText()
                self.onStateChanged?()
            }
        })

        observers.append(nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let errorDescription = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "Unknown"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = "Camera recovered from runtime error: \(errorDescription)"
                self.warningBanner = msg
                self.onErrorReport?(ErrorReportMessage(code: "SESSION_RUNTIME_ERROR", severity: "warning", message: msg, recoverable: true))
                await self.startSessionRunning()
                self.updateLiveStatusText()
                self.onStateChanged?()
            }
        })

        observers.append(nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshThermalState()
            }
        })

        refreshThermalState()
    }

    private func refreshThermalState() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalStateName = "nominal"
        case .fair: thermalStateName = "fair"
        case .serious:
            thermalStateName = "serious"
            warningBanner = "Device thermal state is Serious — consider lowering FPS or dimming screen."
        case .critical:
            thermalStateName = "critical"
            warningBanner = "Critical temperature — disabling torch to protect hardware."
            if torchEnabled { setTorch(enabled: false) }
        @unknown default: thermalStateName = "nominal"
        }
    }

    private func startTelemetryTimer() {
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioLevels = self.audioEngine.latestLevels
                let stats = self.sampleBridge.consumeStats()
                self.actualMeasuredFPS = stats.fps
                self.droppedVideoFrames = stats.dropped
            }
        }
    }

    private func fail(_ message: String, code: String = "CAMERA_ERROR", recoverable: Bool = true) {
        lastError = message
        statusText = "Attention"
        onErrorReport?(ErrorReportMessage(code: code, severity: recoverable ? "warning" : "error", message: message, recoverable: recoverable))
        onStateChanged?()
    }
}

// MARK: - Session Queue State Box & Non-Isolated Sample Buffer Bridge

/// Owns the AVCaptureSession and all session-queue-bound AVFoundation objects.
/// Safety invariant: All mutating session/device operations execute exclusively on `sessionQueue`.
/// `@MainActor` reads `session` solely for thread-safe AVCaptureVideoPreviewLayer binding and NotificationCenter registration.
private final class SessionStateBox: @unchecked Sendable {
    let session = AVCaptureSession()
    let modeMachine = CaptureModeStateMachine()
    let videoOutput = AVCaptureVideoDataOutput()
    let depthOutput = AVCaptureDepthDataOutput()
    var videoInput: AVCaptureDeviceInput?
}

private final class SampleBufferBridge: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDepthDataOutputDelegate, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var videoHandler: (@Sendable (RawVideoFrame) -> Void)?
        var depthHandler: (@Sendable (RawDepthFrame) -> Void)?
        var orientationDegrees: UInt16 = 90
        var frameCountWindow: Int = 0
        var lastWindowTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var currentFPS: Double = 0
        var droppedCount: UInt64 = 0
    }

    var videoHandler: (@Sendable (RawVideoFrame) -> Void)? {
        get { lock.withLock { $0.videoHandler } }
        set { lock.withLock { $0.videoHandler = newValue } }
    }

    var depthHandler: (@Sendable (RawDepthFrame) -> Void)? {
        get { lock.withLock { $0.depthHandler } }
        set { lock.withLock { $0.depthHandler = newValue } }
    }

    func setOrientationDegrees(_ degrees: UInt16) {
        lock.withLock { $0.orientationDegrees = degrees }
    }

    func consumeStats() -> (fps: Double, dropped: UInt64) {
        lock.withLock { ($0.currentFPS, $0.droppedCount) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        let now = CFAbsoluteTimeGetCurrent()

        let (handler, orientation): ((@Sendable (RawVideoFrame) -> Void)?, UInt16) = lock.withLock { state in
            state.frameCountWindow += 1
            let elapsed = now - state.lastWindowTime
            if elapsed >= 0.5 {
                state.currentFPS = Double(state.frameCountWindow) / elapsed
                state.frameCountWindow = 0
                state.lastWindowTime = now
            }
            return (state.videoHandler, state.orientationDegrees)
        }

        handler?(RawVideoFrame(
            pixelBuffer: pixelBuffer,
            pts: pts,
            duration: dur,
            orientationDegrees: orientation
        ))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.withLock { $0.droppedCount &+= 1 }
    }

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime, connection: AVCaptureConnection) {
        let handler = lock.withLock { $0.depthHandler }
        guard let handler else { return }
        let ptsUs = timestamp.isValid && timestamp.isNumeric
            ? CMTimeConvertScale(timestamp, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
            : 0
        let accuracy = depthData.depthDataAccuracy == .absolute ? "absolute" : "relative"
        handler(RawDepthFrame(depthMap: depthData.depthDataMap, ptsMicroseconds: ptsUs, accuracy: accuracy))
    }
}
