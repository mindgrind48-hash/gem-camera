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
    case recordingInProgress(String)

    public var errorDescription: String? {
        switch self {
        case .noCamera: return "No compatible camera was found."
        case .permissionDenied(let msg): return msg
        case .configuration(let msg): return msg
        case .unsupportedMode(let msg): return msg
        case .recordingInProgress(let msg): return msg
        }
    }
}

public enum CameraOperationResult: Equatable, Sendable {
    case applied
    case clamped(reason: String)
    case rejected(reason: String)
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

private final class AVFoundationFocusBackend: FocusOperationBackend {
    private let videoInput: AVCaptureDeviceInput
    private var device: AVCaptureDevice { videoInput.device }

    init(videoInput: AVCaptureDeviceInput) {
        self.videoInput = videoInput
    }

    var isHardwareCinematicActive: Bool {
        if #available(iOS 26.0, *) {
            return videoInput.isCinematicVideoCaptureEnabled
        }
        return false
    }

    var isCinematicFocusAPIAvailable: Bool {
        if #available(iOS 26.0, *) {
            return true
        }
        return false
    }

    var supportsManualFocus: Bool {
        device.isLockingFocusWithCustomLensPositionSupported
    }

    var supportsContinuousAutoFocus: Bool {
        device.isFocusModeSupported(.continuousAutoFocus)
    }

    var supportsFocusPointOfInterest: Bool {
        device.isFocusPointOfInterestSupported
    }

    func lockForConfiguration() throws {
        try device.lockForConfiguration()
    }

    func unlockForConfiguration() {
        device.unlockForConfiguration()
    }

    func setFocusPointOfInterest(_ point: CGPoint) {
        device.focusPointOfInterest = point
    }

    func setStandardContinuousAutoFocus() {
        device.focusMode = .continuousAutoFocus
    }

    func setStandardLockedFocus(lensPosition: Float) {
        device.setFocusModeLocked(lensPosition: lensPosition, completionHandler: nil)
    }

    func setCinematicTrackingFocus(at point: CGPoint, strong: Bool) {
        if #available(iOS 26.0, *) {
            let mode: AVCaptureDevice.CinematicVideoFocusMode = strong ? .strong : .weak
            device.setCinematicVideoTrackingFocus(at: point, focusMode: mode)
        }
    }

    func setCinematicFixedFocus(at point: CGPoint, strong: Bool) {
        if #available(iOS 26.0, *) {
            let mode: AVCaptureDevice.CinematicVideoFocusMode = strong ? .strong : .weak
            device.setCinematicVideoFixedFocus(at: point, focusMode: mode)
        }
    }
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
    @Published public private(set) var activeFocusSummary: String = "Continuous AF"

    @Published public private(set) var exposureMode: String = "continuousAuto"
    @Published public private(set) var iso: Float = 100
    @Published public private(set) var isoRange: ClosedRange<Float> = 50...1600
    @Published public private(set) var exposureDurationSeconds: Double = 1.0 / 60.0
    @Published public private(set) var exposureDurationRange: ClosedRange<Double> = (1.0 / 8000.0)...(1.0 / 15.0)
    @Published public private(set) var exposureBias: Float = 0.0
    @Published public private(set) var exposureBiasRange: ClosedRange<Float> = -4.0...4.0
    @Published public private(set) var supportsCustomExposure: Bool = true

    @Published public private(set) var whiteBalanceMode: String = "continuousAuto"
    @Published public private(set) var temperatureKelvin: Float = 5200
    @Published public private(set) var tint: Float = 0
    @Published public private(set) var supportsLockedWhiteBalance: Bool = true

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
    public var onAudioInputsChanged: (() -> Void)?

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

    public func handleSceneBecameActive() async {
        guard !activeCameraId.isEmpty else { return }
        if audioPermissionGranted {
            try? audioEngine.reactivateAudioSession()
        }
        await startSessionRunning()
        updateLiveStatusText()
        onStateChanged?()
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

    @discardableResult
    public func selectCamera(id: String) async -> CameraOperationResult {
        if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
            operation: .cameraSwitch,
            isRecording: isRecordingLocal || localRecorder.isRecording
        ) {
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        return await configureCamera(
            cameraId: id,
            mode: captureMode,
            resolution: selectedResolution,
            fps: selectedFPS,
            attachAudio: audioPermissionGranted,
            restrictedOperation: .cameraSwitch
        )
    }

    @discardableResult
    public func setCaptureMode(_ newMode: CaptureMode) async -> CameraOperationResult {
        guard !activeCameraId.isEmpty else {
            return .rejected(reason: "No active camera is configured.")
        }
        if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
            operation: .captureModeChange,
            isRecording: isRecordingLocal || localRecorder.isRecording
        ) {
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        return await configureCamera(
            cameraId: activeCameraId,
            mode: newMode,
            resolution: selectedResolution,
            fps: selectedFPS,
            attachAudio: audioPermissionGranted,
            restrictedOperation: .captureModeChange
        )
    }

    @discardableResult
    public func setFormat(resolution: VideoResolution, fps: Int) async -> CameraOperationResult {
        guard !activeCameraId.isEmpty else {
            return .rejected(reason: "No active camera is configured.")
        }
        if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
            operation: .formatChange,
            isRecording: isRecordingLocal || localRecorder.isRecording
        ) {
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        return await configureCamera(
            cameraId: activeCameraId,
            mode: captureMode,
            resolution: resolution,
            fps: fps,
            attachAudio: audioPermissionGranted,
            restrictedOperation: .formatChange
        )
    }

    @discardableResult
    public func setFrameRate(_ fps: Int) async -> CameraOperationResult {
        await setFormat(resolution: selectedResolution, fps: fps)
    }

    @discardableResult
    private func configureCamera(
        cameraId: String,
        mode: CaptureMode,
        resolution: VideoResolution?,
        fps: Int,
        attachAudio: Bool,
        restrictedOperation: RestrictedRecordingOperation = .formatChange
    ) async -> CameraOperationResult {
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
            let supportsCustomExposure: Bool
            let supportsLockedWhiteBalance: Bool
            let exposureBiasRange: ClosedRange<Float>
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
                    if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
                        operation: restrictedOperation,
                        isRecording: recorder.isRecording
                    ) {
                        throw CameraEngineError.recordingInProgress(reason)
                    }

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
                        let hadDepthBeforeSwitch = box.session.outputs.contains(box.depthOutput)
                        if hadDepthBeforeSwitch {
                            box.session.beginConfiguration()
                            box.session.removeOutput(box.depthOutput)
                            box.session.commitConfiguration()
                        }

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
                            if hadDepthBeforeSwitch && !box.session.outputs.contains(box.depthOutput) && box.session.canAddOutput(box.depthOutput) {
                                box.session.beginConfiguration()
                                box.session.addOutput(box.depthOutput)
                                box.depthOutput.connection(with: .depthData)?.isEnabled = true
                                box.session.commitConfiguration()
                            }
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
                    recorder.syncVideoConnection(
                        stabilizationMode: FormatValidator.stabilizationMode(from: appliedStab),
                        orientationDegrees: currentOrientation,
                        isMirrored: device.position == .front
                    )
                    bridge.setOrientationDegrees(UInt16(currentOrientation))

                    let activeZoomRange = FormatValidator.zoomRange(
                        for: device,
                        format: device.activeFormat,
                        mode: transition.appliedMode
                    )
                    let currentZoom = CinematicZoomBoundsPolicy.clampZoom(
                        Double(device.videoZoomFactor),
                        to: activeZoomRange
                    )
                    if abs(Double(device.videoZoomFactor) - currentZoom) > 0.001,
                       (try? device.lockForConfiguration()) != nil {
                        defer { device.unlockForConfiguration() }
                        device.videoZoomFactor = CGFloat(currentZoom)
                    }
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

                    let safeMinBias: Float = device.minExposureTargetBias.isFinite ? device.minExposureTargetBias : -4.0
                    let safeMaxBias: Float = (device.maxExposureTargetBias.isFinite && device.maxExposureTargetBias > safeMinBias)
                        ? device.maxExposureTargetBias
                        : max(safeMinBias + 0.1, 4.0)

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
                        zoomRange: activeZoomRange,
                        zoomFactor: currentZoom,
                        switchOvers: device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
                        isoRange: format.minISO...max(format.minISO + 1, format.maxISO),
                        iso: device.iso,
                        durationRange: minDur...max(minDur * 1.1, maxDur),
                        durationSeconds: CMTimeGetSeconds(device.exposureDuration),
                        hasTorch: device.hasTorch,
                        supportsManualFocus: device.isLockingFocusWithCustomLensPositionSupported && (transition.appliedMode != .cinematic),
                        supportsCustomExposure: device.isExposureModeSupported(.custom),
                        supportsLockedWhiteBalance: device.isWhiteBalanceModeSupported(.locked),
                        exposureBiasRange: safeMinBias...safeMaxBias,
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
            supportsCustomExposure = s.supportsCustomExposure
            supportsLockedWhiteBalance = s.supportsLockedWhiteBalance
            exposureBiasRange = s.exposureBiasRange
            if s.mode == .cinematic {
                focusMode = "continuousAuto"
                activeFocusSummary = "Cinematic AF (Tap preview to track)"
            } else {
                activeFocusSummary = (focusMode == "locked") ? String(format: "Manual %.2f", lensPosition) : "Continuous AF"
            }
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
            if s.mode != mode || (resolution != nil && s.resolution != resolution) || s.fps != fps {
                return .clamped(reason: s.warning ?? "Adjusted configuration to supported hardware limits.")
            }
            return .applied

        case .failure(let error):
            if case CameraEngineError.recordingInProgress(let reason) = error {
                warningBanner = reason
                onStateChanged?()
                return .rejected(reason: reason)
            }
            fail(error.localizedDescription, code: "CAMERA_CONFIG_FAILED", recoverable: true)
            return .rejected(reason: error.localizedDescription)
        }
    }

    // MARK: - Live Pro Camera Controls (Safe Clamping on Session Queue)

    @discardableResult
    public func setZoom(_ value: Double) -> CameraOperationResult {
        let clamped = CinematicZoomBoundsPolicy.clampZoom(value, to: zoomRange)
        let wasClamped = abs(clamped - value) > 0.001
        let activeMode = captureMode
        zoomFactor = clamped
        let box = stateBox
        sessionQueue.async {
            guard let input = box.videoInput else { return }
            let device = input.device
            let liveMode: CaptureMode
            if #available(iOS 26.0, *), input.isCinematicVideoCaptureEnabled {
                liveMode = .cinematic
            } else {
                liveMode = activeMode == .cinematic ? .standard : activeMode
            }
            let hardwareRange = FormatValidator.zoomRange(for: device, format: device.activeFormat, mode: liveMode)
            let safeZoom = CinematicZoomBoundsPolicy.clampZoom(clamped, to: hardwareRange)
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.videoZoomFactor = CGFloat(safeZoom)
            } catch {}
        }
        onStateChanged?()
        if wasClamped {
            let rangeDesc = String(format: "%.1fx–%.1fx", zoomRange.lowerBound, zoomRange.upperBound)
            return .clamped(reason: "Zoom clamped to \(activeMode.title) mode limits (\(rangeDesc)).")
        }
        return .applied
    }

    @discardableResult
    public func setFocus(
        mode: String,
        lensPosition: Float? = nil,
        pointOfInterest: CGPoint? = nil,
        cinematicStyle: CinematicTapFocusStyle = .trackingStrong
    ) async -> CameraOperationResult {
        let box = stateBox
        let executionResult: FocusExecutionResult = await withCheckedContinuation { continuation in
            sessionQueue.async {
                guard let input = box.videoInput else {
                    continuation.resume(returning: .rejected(reason: "No active camera input is configured."))
                    return
                }
                let backend = AVFoundationFocusBackend(videoInput: input)
                let outcome = FocusOperationCoordinator.execute(
                    on: backend,
                    requestedMode: mode,
                    requestedLensPosition: lensPosition,
                    pointOfInterest: pointOfInterest,
                    cinematicStyle: cinematicStyle
                )
                continuation.resume(returning: outcome)
            }
        }

        switch executionResult {
        case .appliedStandardContinuousAuto:
            focusMode = "continuousAuto"
            activeFocusSummary = pointOfInterest != nil ? "AF Point Set" : "Continuous AF"
            onStateChanged?()
            return .applied

        case .appliedStandardLocked(let clampedPos):
            focusMode = "locked"
            self.lensPosition = clampedPos
            activeFocusSummary = String(format: "Manual %.2f", clampedPos)
            onStateChanged?()
            return .applied

        case .appliedCinematicTracking(_, let strong):
            focusMode = "continuousAuto"
            activeFocusSummary = strong ? "Cinematic Tracking (Strong)" : "Cinematic Tracking (Weak)"
            warningBanner = nil
            onStateChanged?()
            return .applied

        case .appliedCinematicFixed(_, let strong):
            focusMode = "continuousAuto"
            activeFocusSummary = strong ? "Cinematic Fixed Focus (Strong)" : "Cinematic Fixed Focus (Weak)"
            warningBanner = nil
            onStateChanged?()
            return .applied

        case .rejected(let reason):
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
    }

    @discardableResult
    public func setExposure(mode: String, iso: Float? = nil, durationSeconds: Double? = nil, bias: Float? = nil, pointOfInterest: CGPoint? = nil) -> CameraOperationResult {
        guard ["continuousAuto", "custom", "locked"].contains(mode) else {
            return .rejected(reason: "Unsupported exposure mode '\(mode)'.")
        }
        if mode == "custom" && !supportsCustomExposure {
            return .rejected(reason: "Custom exposure is unsupported on the active camera.")
        }
        if let iso, !iso.isFinite {
            return .rejected(reason: "Invalid ISO value.")
        }
        if let durationSeconds, (!durationSeconds.isFinite || durationSeconds <= 0) {
            return .rejected(reason: "Invalid exposure duration value.")
        }
        if let bias, !bias.isFinite {
            return .rejected(reason: "Invalid exposure bias value.")
        }
        if let poi = pointOfInterest, (!poi.x.isFinite || !poi.y.isFinite) {
            return .rejected(reason: "Invalid exposure point of interest.")
        }

        let clampedISO = iso.map { min(max($0, isoRange.lowerBound), isoRange.upperBound) }
        let clampedDur = durationSeconds.map { min(max($0, exposureDurationRange.lowerBound), exposureDurationRange.upperBound) }
        let clampedBias = bias.map { min(max($0, exposureBiasRange.lowerBound), exposureBiasRange.upperBound) }
        let normalizedPOI = pointOfInterest.map { CGPoint(x: min(max($0.x, 0), 1), y: min(max($0.y, 0), 1)) }

        var clampReasons: [String] = []
        if let raw = iso, let clamped = clampedISO, abs(raw - clamped) > 0.5 {
            clampReasons.append("ISO clamped to \(Int(isoRange.lowerBound))–\(Int(isoRange.upperBound))")
        }
        if let raw = durationSeconds, let clamped = clampedDur, abs(raw - clamped) > 1e-6 {
            clampReasons.append("Shutter duration clamped to active format limits")
        }
        if let raw = bias, let clamped = clampedBias, abs(raw - clamped) > 0.01 {
            clampReasons.append("Exposure bias clamped to active range")
        }

        let box = stateBox
        sessionQueue.async {
            guard let device = box.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if let poi = normalizedPOI, device.isExposurePointOfInterestSupported {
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
        if !clampReasons.isEmpty {
            return .clamped(reason: clampReasons.joined(separator: "; "))
        }
        return .applied
    }

    @discardableResult
    public func setWhiteBalance(mode: String, temperatureKelvin: Float? = nil, tint: Float? = nil) -> CameraOperationResult {
        guard ["continuousAuto", "locked"].contains(mode) else {
            return .rejected(reason: "Unsupported white balance mode '\(mode)'.")
        }
        if mode == "locked" && !supportsLockedWhiteBalance {
            return .rejected(reason: "Locked white balance is unsupported on the active camera.")
        }
        if let temperatureKelvin, !temperatureKelvin.isFinite {
            return .rejected(reason: "Invalid white balance temperature.")
        }
        if let tint, !tint.isFinite {
            return .rejected(reason: "Invalid white balance tint.")
        }

        let rawTemp = temperatureKelvin ?? self.temperatureKelvin
        let rawTint = tint ?? self.tint
        let clampedTemp = min(max(rawTemp, 2500), 10000)
        let clampedTint = min(max(rawTint, -150), 150)
        let wasClamped = abs(rawTemp - clampedTemp) > 0.5 || abs(rawTint - clampedTint) > 0.5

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
        if wasClamped {
            return .clamped(reason: "White balance clamped to 2500–10000K / -150–150 tint.")
        }
        return .applied
    }

    @discardableResult
    public func setSimulatedAperture(_ value: Float) -> CameraOperationResult {
        if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
            operation: .simulatedApertureChange,
            isRecording: isRecordingLocal || localRecorder.isRecording
        ) {
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        guard isSimulatedApertureSupported, let range = simulatedApertureRange else {
            let reason = "Simulated Aperture is only adjustable while Cinematic mode is active."
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        let decision = CinematicSimulatedAperturePolicy.evaluate(
            requested: value,
            minAperture: range.lowerBound,
            maxAperture: range.upperBound,
            isRecording: isRecordingLocal || localRecorder.isRecording
        )
        guard case .apply(let clamped) = decision else {
            let reason = "Simulated Aperture cannot be applied for the current format or recording state."
            warningBanner = reason
            onStateChanged?()
            return .rejected(reason: reason)
        }
        let wasClamped = abs(clamped - value) > 0.001
        simulatedAperture = clamped
        let box = stateBox
        let recorder = localRecorder
        sessionQueue.async {
            guard #available(iOS 26.0, *),
                  let input = box.videoInput,
                  input.isCinematicVideoCaptureEnabled else {
                return
            }
            let format = input.device.activeFormat
            let hwDecision = CinematicSimulatedAperturePolicy.evaluate(
                requested: clamped,
                minAperture: format.minSimulatedAperture,
                maxAperture: format.maxSimulatedAperture,
                isRecording: recorder.isRecording
            )
            if case .apply(let safeAperture) = hwDecision {
                input.simulatedAperture = safeAperture
            }
        }
        onStateChanged?()
        if wasClamped {
            return .clamped(reason: String(format: "Simulated aperture clamped to supported range (f/%.1f–f/%.1f).", range.lowerBound, range.upperBound))
        }
        return .applied
    }
    @discardableResult
    public func setStabilization(_ mode: String) -> CameraOperationResult {
        guard availableStabilizationModes.contains(mode) else {
            return .rejected(reason: "Stabilization mode '\(mode)' unsupported on active format.")
        }
        stabilizationMode = mode
        let box = stateBox
        let recorder = localRecorder
        let stabMode = FormatValidator.stabilizationMode(from: mode)
        let orientation = orientationDegrees
        let isFront = (activeCameraPosition == "front")
        sessionQueue.async {
            if let conn = box.videoOutput.connection(with: .video) {
                conn.preferredVideoStabilizationMode = stabMode
            }
            recorder.syncVideoConnection(stabilizationMode: stabMode, orientationDegrees: orientation, isMirrored: isFront)
        }
        onStateChanged?()
        return .applied
    }

    @discardableResult
    public func setTorch(enabled: Bool, level: Float? = nil) -> CameraOperationResult {
        if let level, !level.isFinite {
            return .rejected(reason: "Invalid torch level.")
        }
        guard hasTorch else {
            torchEnabled = false
            if enabled {
                warningBanner = "Torch is unavailable on the selected camera."
                onStateChanged?()
                return .rejected(reason: "Active camera has no torch.")
            }
            onStateChanged?()
            return .applied
        }
        let rawLevel = level ?? torchLevel
        let clampedLevel = min(max(rawLevel, 0.05), 1.0)
        let wasClamped = enabled && abs(rawLevel - clampedLevel) > 0.001
        torchEnabled = enabled
        torchLevel = clampedLevel
        let box = stateBox
        sessionQueue.async { [weak self] in
            guard let device = box.videoInput?.device, device.hasTorch else { return }
            if enabled && !device.isTorchAvailable {
                Task { @MainActor [weak self] in
                    self?.torchEnabled = false
                    self?.warningBanner = "Torch is currently unavailable (thermal or hardware limit)."
                    self?.onStateChanged?()
                }
                return
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if enabled {
                    try device.setTorchModeOn(level: clampedLevel)
                } else {
                    device.torchMode = .off
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.torchEnabled = false
                    self?.warningBanner = "Torch control failed: \(error.localizedDescription)"
                    self?.onStateChanged?()
                }
            }
        }
        onStateChanged?()
        if wasClamped {
            return .clamped(reason: "Torch level clamped to 0.05–1.0.")
        }
        return .applied
    }

    @discardableResult
    public func setOrientation(degrees: Int) -> CameraOperationResult {
        let valid = [0, 90, 180, 270].contains(degrees) ? degrees : 90
        let wasClamped = (valid != degrees)
        orientationDegrees = valid
        let box = stateBox
        let bridge = sampleBridge
        let recorder = localRecorder
        let stabMode = FormatValidator.stabilizationMode(from: stabilizationMode)
        let isFront = (activeCameraPosition == "front")
        sessionQueue.async {
            if let conn = box.videoOutput.connection(with: .video),
               conn.isVideoRotationAngleSupported(CGFloat(valid)) {
                conn.videoRotationAngle = CGFloat(valid)
            }
            if !recorder.isRecording {
                recorder.syncVideoConnection(stabilizationMode: stabMode, orientationDegrees: valid, isMirrored: isFront)
            }
            bridge.setOrientationDegrees(UInt16(valid))
        }
        onStateChanged?()
        if wasClamped {
            return .clamped(reason: "Orientation adjusted to supported angle (\(valid)°).")
        }
        return .applied
    }

    @discardableResult
    public func selectMicrophone(id: String) -> CameraOperationResult {
        do {
            try audioEngine.selectMicrophone(id: id)
            activeMicrophoneId = id
            audioErrorMessage = nil
            onStateChanged?()
            return .applied
        } catch {
            let msg = error.localizedDescription
            audioErrorMessage = msg
            warningBanner = msg
            onErrorReport?(ErrorReportMessage(code: "MIC_SELECT_FAILED", severity: "warning", message: msg, recoverable: true))
            onStateChanged?()
            return .rejected(reason: msg)
        }
    }

    @discardableResult
    public func toggleLocalRecording(start: Bool) async -> CameraOperationResult {
        let recorder = localRecorder
        let orientation = orientationDegrees

        let opResult: CameraOperationResult = await withCheckedContinuation { continuation in
            sessionQueue.async {
                if start {
                    if recorder.isRecording {
                        continuation.resume(returning: .applied)
                        return
                    }
                    let started = recorder.startRecording(orientationDegrees: orientation) { [weak self] result in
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
                    if started {
                        continuation.resume(returning: .applied)
                    } else {
                        continuation.resume(returning: .rejected(reason: "Unable to start local movie recording (no active camera connection)."))
                    }
                } else {
                    _ = recorder.stopRecording()
                    continuation.resume(returning: .applied)
                }
            }
        }

        if start, case .applied = opResult {
            isRecordingLocal = true
        } else if !start {
            isRecordingLocal = recorder.isRecording
        } else if case .rejected(let reason) = opResult {
            warningBanner = reason
        }
        onStateChanged?()
        return opResult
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

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeRaw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let optionsRaw = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                if typeRaw == AVAudioSession.InterruptionType.began.rawValue {
                    self.warningBanner = "Audio session interrupted."
                    self.onStateChanged?()
                } else if typeRaw == AVAudioSession.InterruptionType.ended.rawValue {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    if options.contains(.shouldResume) && self.audioPermissionGranted {
                        do {
                            try self.audioEngine.reactivateAudioSession()
                            self.audioErrorMessage = nil
                        } catch {
                            self.audioErrorMessage = "Audio resume failed: \(error.localizedDescription)"
                        }
                        self.onStateChanged?()
                    }
                }
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = CapabilityManifest.discoverAudioInputs()
                self.availableAudioInputs = updated
                if !updated.contains(where: { $0.id == self.activeMicrophoneId }) {
                    self.activeMicrophoneId = updated.first?.id ?? ""
                }
                self.onAudioInputsChanged?()
                self.onStateChanged?()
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
