import AVFoundation
import Foundation

public struct CaptureModeTransitionResult: Sendable {
    public let appliedMode: CaptureMode
    public let appliedResolution: VideoResolution
    public let appliedFPS: Int
    public let revision: UInt64
    public let warningMessage: String?
    public let isCinematicMetadataSupported: Bool
}

public enum RestrictedRecordingOperation: String, CaseIterable, Sendable {
    case cameraSwitch = "Switching cameras"
    case captureModeChange = "Changing capture mode"
    case formatChange = "Changing resolution or frame rate"
    case simulatedApertureChange = "Changing simulated aperture"
    case cinematicMetadataChange = "Changing Cinematic metadata settings"
}

public enum RecordingTransitionDecision: Equatable, Sendable {
    case allow
    case reject(reason: String)
}

/// Consistent, unit-testable safety policy preventing unsupported capture-session
/// reconfigurations while local movie recording is active.
public enum RecordingTransitionPolicy {
    public static func evaluate(
        operation: RestrictedRecordingOperation,
        isRecording: Bool
    ) -> RecordingTransitionDecision {
        guard !isRecording else {
            return .reject(reason: "\(operation.rawValue) is not allowed while movie recording is active. Stop recording first.")
        }
        return .allow
    }
}

/// Pure, unit-testable runtime availability evaluator confirming that iOS 26 runtime
/// devices always skip iOS 27 movie-output Cinematic metadata controls, even when
/// compiled using Xcode 27 / iOS 27 SDK.
public enum CinematicMetadataRuntimePolicy {
    public static func canEnableEditableMetadata(
        sdkSupportsIOS27APIs: Bool,
        runtimeOSMajorVersion: Int,
        captureMode: CaptureMode,
        movieOutputSupportsMetadata: Bool,
        isRecording: Bool
    ) -> Bool {
        guard sdkSupportsIOS27APIs,
              runtimeOSMajorVersion >= 27,
              captureMode == .cinematic,
              movieOutputSupportsMetadata,
              !isRecording else {
            return false
        }
        return true
    }
}

public enum SimulatedApertureDecision: Equatable, Sendable {
    case apply(Float)
    case blockedWhileRecording
    case invalidBounds
}

/// Pure, unit-testable policy enforcing simulated aperture clamping and the
/// Apple/recording safety rule prohibiting simulated aperture mutation while recording.
public enum CinematicSimulatedAperturePolicy {
    public static func evaluate(
        requested: Float,
        minAperture: Float,
        maxAperture: Float,
        isRecording: Bool
    ) -> SimulatedApertureDecision {
        guard !isRecording else {
            return .blockedWhileRecording
        }
        guard requested.isFinite, requested > 0, minAperture.isFinite, maxAperture.isFinite,
              minAperture > 0, maxAperture >= minAperture else {
            return .invalidBounds
        }
        let clamped = min(max(requested, minAperture), maxAperture)
        return .apply(clamped)
    }
}

/// Dedicated Cinematic tap-to-focus behavior backed by Apple's iOS 26.0+ Cinematic focus APIs:
/// - `.trackingStrong` (default for preview tap-to-focus): calls `setCinematicVideoTrackingFocus(at:focusMode: .strong)`
///   to detect and continuously track the tapped subject until it leaves the scene.
/// - `.trackingWeak`: calls `setCinematicVideoTrackingFocus(at:focusMode: .weak)`.
/// - `.fixedStrong` / `.fixedWeak`: calls `setCinematicVideoFixedFocus(at:focusMode:)` to lock focus at a fixed distance.
public enum CinematicTapFocusStyle: String, Codable, Sendable, Equatable {
    case trackingStrong
    case trackingWeak
    case fixedStrong
    case fixedWeak

    public var isTracking: Bool {
        self == .trackingStrong || self == .trackingWeak
    }

    public var isStrong: Bool {
        self == .trackingStrong || self == .fixedStrong
    }
}

/// Abstract hardware backend enabling deterministic unit testing of Standard vs. Cinematic
/// focus execution paths (and verifying that generic `focusMode`, `setFocusModeLocked`, and
/// `focusPointOfInterest` are never used for Cinematic focusing).
public protocol FocusOperationBackend: AnyObject {
    var isHardwareCinematicActive: Bool { get }
    var isCinematicFocusAPIAvailable: Bool { get }
    var supportsManualFocus: Bool { get }
    var supportsContinuousAutoFocus: Bool { get }
    var supportsFocusPointOfInterest: Bool { get }

    func lockForConfiguration() throws
    func unlockForConfiguration()

    func setFocusPointOfInterest(_ point: CGPoint)
    func setStandardContinuousAutoFocus()
    func setStandardLockedFocus(lensPosition: Float)

    func setCinematicTrackingFocus(at point: CGPoint, strong: Bool)
    func setCinematicFixedFocus(at point: CGPoint, strong: Bool)
}

public enum FocusExecutionResult: Equatable, Sendable {
    case appliedStandardContinuousAuto(pointOfInterest: CGPoint?)
    case appliedStandardLocked(lensPosition: Float)
    case appliedCinematicTracking(point: CGPoint, strong: Bool)
    case appliedCinematicFixed(point: CGPoint, strong: Bool)
    case rejected(reason: String)

    public var isApplied: Bool {
        if case .rejected = self { return false }
        return true
    }
}

/// Coordinates Standard and Cinematic focus operations strictly against live hardware state:
/// - In Cinematic mode (`backend.isHardwareCinematicActive == true`), NEVER assigns `device.focusMode`,
///   NEVER calls `setFocusModeLocked`, and NEVER relies on `focusPointOfInterest` alone.
///   Instead invokes Apple's dedicated `setCinematicVideoTrackingFocus(at:focusMode:)` (or fixed focus).
/// - In Standard/Depth mode, sets `focusPointOfInterest` (when requested and supported) followed by
///   `device.focusMode = .continuousAutoFocus` or `setFocusModeLocked(lensPosition:)` to initiate focusing.
public enum FocusOperationCoordinator {
    public static func execute<Backend: FocusOperationBackend>(
        on backend: Backend,
        requestedMode: String,
        requestedLensPosition: Float?,
        pointOfInterest: CGPoint?,
        cinematicStyle: CinematicTapFocusStyle = .trackingStrong
    ) -> FocusExecutionResult {
        if backend.isHardwareCinematicActive {
            // Prohibit all generic manual/locked focus-mode changes while Cinematic capture is active.
            if requestedMode != "continuousAuto" || requestedLensPosition != nil {
                return .rejected(
                    reason: "Manual focus mode changes are prohibited while Cinematic capture is active; tap the preview to track a subject."
                )
            }

            // Do not treat missing point or focusPointOfInterest alone as an actual Cinematic focus operation.
            guard let rawPoint = pointOfInterest else {
                return .rejected(
                    reason: "Generic focus-mode changes are prohibited while Cinematic capture is active; tap a preview point to engage Cinematic tracking focus."
                )
            }

            guard let point = normalizedPoint(rawPoint) else {
                return .rejected(reason: "Invalid focus point coordinates.")
            }

            guard backend.isCinematicFocusAPIAvailable else {
                return .rejected(reason: "Dedicated Cinematic focus APIs require iOS 26.0 or newer.")
            }

            do {
                try backend.lockForConfiguration()
            } catch {
                return .rejected(reason: "Unable to lock camera hardware for Cinematic focus: \(error.localizedDescription)")
            }
            defer { backend.unlockForConfiguration() }

            if cinematicStyle.isTracking {
                backend.setCinematicTrackingFocus(at: point, strong: cinematicStyle.isStrong)
                return .appliedCinematicTracking(point: point, strong: cinematicStyle.isStrong)
            } else {
                backend.setCinematicFixedFocus(at: point, strong: cinematicStyle.isStrong)
                return .appliedCinematicFixed(point: point, strong: cinematicStyle.isStrong)
            }
        }

        // Standard / Depth capture mode: ordinary AVFoundation focus APIs.
        var validatedPOI: CGPoint? = nil
        if let rawPoint = pointOfInterest {
            guard let normalized = normalizedPoint(rawPoint) else {
                return .rejected(reason: "Invalid focus point coordinates.")
            }
            guard backend.supportsFocusPointOfInterest else {
                return .rejected(reason: "Tap-to-focus point of interest is unsupported on the active camera.")
            }
            validatedPOI = normalized
        }

        if requestedMode == "locked" {
            guard backend.supportsManualFocus else {
                return .rejected(reason: "Manual lens focus is unsupported on the active camera.")
            }
            let rawPos = requestedLensPosition ?? 0.5
            guard rawPos.isFinite else {
                return .rejected(reason: "Invalid manual focus lens position.")
            }
            let clampedPos = min(max(rawPos, 0.0), 1.0)
            do {
                try backend.lockForConfiguration()
            } catch {
                return .rejected(reason: "Unable to lock camera hardware for manual focus: \(error.localizedDescription)")
            }
            defer { backend.unlockForConfiguration() }

            if let poi = validatedPOI {
                backend.setFocusPointOfInterest(poi)
            }
            backend.setStandardLockedFocus(lensPosition: clampedPos)
            return .appliedStandardLocked(lensPosition: clampedPos)
        }

        guard backend.supportsContinuousAutoFocus else {
            return .rejected(reason: "Continuous autofocus is unsupported on the active camera.")
        }

        do {
            try backend.lockForConfiguration()
        } catch {
            return .rejected(reason: "Unable to lock camera hardware for autofocus: \(error.localizedDescription)")
        }
        defer { backend.unlockForConfiguration() }

        if let poi = validatedPOI {
            backend.setFocusPointOfInterest(poi)
        }
        // Per Apple documentation, setting focusPointOfInterest alone does not initiate focusing;
        // assigning focusMode = .continuousAutoFocus starts the actual focusing operation.
        backend.setStandardContinuousAutoFocus()
        return .appliedStandardContinuousAuto(pointOfInterest: validatedPOI)
    }

    private static func normalizedPoint(_ point: CGPoint) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return CGPoint(
            x: min(max(point.x, 0.0), 1.0),
            y: min(max(point.y, 0.0), 1.0)
        )
    }
}

/// Abstract backend enabling deterministic unit testing of Depth mode rollback
/// and mode-to-session truth invariants without physical camera hardware.
public protocol DepthTransitionBackend: AnyObject {
    associatedtype DepthFormatToken: Equatable
    var activeDepthFormat: DepthFormatToken? { get set }
    var isDepthOutputAttached: Bool { get }
    var isCinematicEnabled: Bool { get set }

    func canAddDepthOutput() -> Bool
    func addDepthOutput()
    func removeDepthOutput()
    func enableDepthConnection() -> Bool
    func isDepthFormatCompatibleWithCurrentFormat(_ format: DepthFormatToken) -> Bool
}

public struct DepthActivationOutcome: Sendable, Equatable {
    public let actualMode: CaptureMode
    public let warningMessage: String?
}

/// Pure, reusable Depth activation & rollback helper used both in production logic verification
/// and unit tests to guarantee `activeDepthDataFormat` restoration and exact mode consistency.
public enum DepthModeRollbackCoordinator {
    public static func activateDepth<Backend: DepthTransitionBackend>(
        on backend: Backend,
        candidateDepthFormat: Backend.DepthFormatToken?,
        previousDepthFormat: Backend.DepthFormatToken?,
        restorePreviousFormatOnFailure: () -> Void = {}
    ) -> DepthActivationOutcome {
        let alreadyHadDepthOutput = backend.isDepthOutputAttached

        guard let bestDepth = candidateDepthFormat else {
            restoreDepthState(
                on: backend,
                previousDepthFormat: previousDepthFormat,
                hadDepthOutput: alreadyHadDepthOutput,
                restorePreviousFormat: restorePreviousFormatOnFailure
            )
            return DepthActivationOutcome(
                actualMode: inspectActualMode(backend),
                warningMessage: "Selected format exposes no supported depth data format; restored previous depth configuration."
            )
        }

        if !alreadyHadDepthOutput {
            guard backend.canAddDepthOutput() else {
                restoreDepthState(
                    on: backend,
                    previousDepthFormat: previousDepthFormat,
                    hadDepthOutput: false,
                    restorePreviousFormat: restorePreviousFormatOnFailure
                )
                return DepthActivationOutcome(
                    actualMode: inspectActualMode(backend),
                    warningMessage: "Depth output cannot coexist with current session outputs; restored previous configuration."
                )
            }
            backend.addDepthOutput()
        }

        backend.activeDepthFormat = bestDepth

        guard backend.enableDepthConnection() else {
            if !alreadyHadDepthOutput && backend.isDepthOutputAttached {
                backend.removeDepthOutput()
            }
            restoreDepthState(
                on: backend,
                previousDepthFormat: previousDepthFormat,
                hadDepthOutput: alreadyHadDepthOutput,
                restorePreviousFormat: restorePreviousFormatOnFailure
            )
            return DepthActivationOutcome(
                actualMode: inspectActualMode(backend),
                warningMessage: "Depth data connection could not be enabled; restored previous depth configuration."
            )
        }

        return DepthActivationOutcome(actualMode: inspectActualMode(backend), warningMessage: nil)
    }

    private static func restoreDepthState<Backend: DepthTransitionBackend>(
        on backend: Backend,
        previousDepthFormat: Backend.DepthFormatToken?,
        hadDepthOutput: Bool,
        restorePreviousFormat: () -> Void
    ) {
        restorePreviousFormat()
        if let prev = previousDepthFormat, backend.isDepthFormatCompatibleWithCurrentFormat(prev) {
            backend.activeDepthFormat = prev
        } else {
            backend.activeDepthFormat = nil
        }
        if !hadDepthOutput && backend.isDepthOutputAttached {
            backend.removeDepthOutput()
        } else if hadDepthOutput && !backend.isDepthOutputAttached && backend.canAddDepthOutput() {
            backend.addDepthOutput()
            _ = backend.enableDepthConnection()
        }
    }

    public static func inspectActualMode<Backend: DepthTransitionBackend>(_ backend: Backend) -> CaptureMode {
        if backend.isCinematicEnabled {
            return .cinematic
        }
        if backend.isDepthOutputAttached && backend.activeDepthFormat != nil {
            return .depth
        }
        return .standard
    }
}

/// Manages mutually exclusive AVFoundation capture modes (Standard, Cinematic, Depth)
/// strictly on the dedicated capture session serial queue with full rollback safety.
public final class CaptureModeStateMachine {
    /// Reflects whether the compiling Xcode SDK exposes Apple's iOS 27.0+ `AVCaptureMovieFileOutput`
    /// editable Cinematic metadata APIs (`isCinematicVideoMetadataCaptureSupported`,
    /// `isCinematicVideoMetadataCaptureEnabled`, `automaticallyAdjustsCinematicVideoMetadataCaptureEnabled`).
    /// - Xcode 26.6 ships Swift 6.3 + iOS 26.5 SDK (`compiler(<6.4)`) -> `false`.
    /// - Xcode 27.x ships Swift 6.4 + iOS 27.x SDK (`compiler(>=6.4)`) -> `true` (unless `GEM_DISABLE_IOS27_SDK_APIS` is defined).
    /// Even when `true` at compile time, runtime availability is still gated by `if #available(iOS 27.0, *)`.
    public static var isEditableCinematicMetadataAPIAvailableInSDK: Bool {
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        return true
        #else
        return false
        #endif
    }

    public private(set) var mode: CaptureMode = .standard
    public private(set) var revision: UInt64 = 0

    public init() {}

    /// Executes an atomic capture-session reconfiguration respecting Apple's AVFoundation constraints:
    /// - Rejects reconfiguration immediately while local movie recording is active.
    /// - Captures full prior state before mutation and rolls back cleanly on any failure.
    /// - Detaches `AVCaptureDepthDataOutput` before enabling `isCinematicVideoCaptureEnabled`.
    /// - Restores previous `activeDepthDataFormat` if Depth mode configuration fails.
    /// - Preserves native iOS 26.0+ Cinematic capture (`isCinematicVideoCaptureSupported`,
    ///   `isCinematicVideoCaptureEnabled`, `simulatedAperture`, `videoFrameRateRangeForCinematicVideo`,
    ///   `videoMinZoomFactorForCinematicVideo`, `videoMaxZoomFactorForCinematicVideo`).
    /// - Clamps `simulatedAperture` to `[minSimulatedAperture, maxSimulatedAperture]` and never mutates it while recording.
    /// - Optionally configures iOS 27.0+ `AVCaptureMovieFileOutput` Cinematic metadata capture only when
    ///   compiled with the iOS 27 SDK (`compiler(>=6.4)`) and running on iOS 27.0+, disabling
    ///   `automaticallyAdjustsCinematicVideoMetadataCaptureEnabled` before mutating `isCinematicVideoMetadataCaptureEnabled`.
    /// - Computes `appliedMode` and `isCinematicMetadataSupported` from actual post-commit session/runtime state.
    public func applyConfiguration(
        requestedMode: CaptureMode,
        requestedResolution: VideoResolution?,
        requestedFPS: Int,
        session: AVCaptureSession,
        videoInput: AVCaptureDeviceInput,
        videoDataOutput: AVCaptureVideoDataOutput,
        depthOutput: AVCaptureDepthDataOutput,
        movieOutput: AVCaptureMovieFileOutput?
    ) throws -> CaptureModeTransitionResult {
        if case .reject(let reason) = RecordingTransitionPolicy.evaluate(
            operation: .captureModeChange,
            isRecording: movieOutput?.isRecording ?? false
        ) {
            throw CameraEngineError.recordingInProgress(reason)
        }

        let device = videoInput.device
        var targetMode = requestedMode
        var targetFPS = requestedFPS
        var warning: String?

        // Snapshot prior device & session state for safe rollback on failure.
        let previousFormat = device.activeFormat
        let previousMinDuration = device.activeVideoMinFrameDuration
        let previousMaxDuration = device.activeVideoMaxFrameDuration
        let previousDepthFormat = device.activeDepthDataFormat
        let hadDepthOutput = session.outputs.contains(depthOutput)
        var previousCinematicEnabled = false
        var previousSimulatedAperture: Float = 0
        if #available(iOS 26.0, *) {
            previousCinematicEnabled = videoInput.isCinematicVideoCaptureEnabled
            previousSimulatedAperture = videoInput.simulatedAperture
        }

        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        var previousAutoAdjustsCinematicMetadata = true
        var previousCinematicMetadataEnabled = false
        if #available(iOS 27.0, *), let movieOutput {
            previousAutoAdjustsCinematicMetadata = movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled
            previousCinematicMetadataEnabled = movieOutput.isCinematicVideoMetadataCaptureEnabled
        }
        #endif

        // 1. Dynamically locate a compatible format for the requested mode + resolution + FPS.
        var candidate = FormatValidator.bestFormat(
            for: device,
            mode: targetMode,
            resolution: requestedResolution,
            fps: targetFPS
        )

        if candidate == nil {
            let modeRates = FormatValidator.availableFrameRates(for: device, mode: targetMode, resolution: requestedResolution)
                + FormatValidator.availableFrameRates(for: device, mode: targetMode, resolution: nil)
            if let fallbackFPS = modeRates.filter({ $0 <= targetFPS }).max() ?? modeRates.max() {
                candidate = FormatValidator.bestFormat(
                    for: device,
                    mode: targetMode,
                    resolution: requestedResolution,
                    fps: fallbackFPS
                )
                if candidate != nil {
                    warning = "\(targetMode.title) mode on \(device.localizedName) adjusted frame rate from \(targetFPS) fps to \(fallbackFPS) fps."
                    targetFPS = fallbackFPS
                }
            }
        }

        if candidate == nil && targetMode != .standard {
            let unavailableName = targetMode.title
            targetMode = .standard
            candidate = FormatValidator.bestFormat(
                for: device,
                mode: .standard,
                resolution: requestedResolution,
                fps: requestedFPS
            ) ?? FormatValidator.bestFormat(
                for: device,
                mode: .standard,
                resolution: nil,
                fps: 30
            )
            warning = "\(unavailableName) capture is not supported by \(device.localizedName); switched safely to Standard mode."
            if let c = candidate {
                targetFPS = c.fps
            }
        }

        guard let validated = candidate else {
            throw CameraEngineError.unsupportedMode("No compatible video format exists for \(device.localizedName).")
        }

        @available(iOS 26.0, *)
        func applyClampedSimulatedApertureIfAllowed(_ aperture: Float, for format: AVCaptureDevice.Format) {
            let decision = CinematicSimulatedAperturePolicy.evaluate(
                requested: aperture,
                minAperture: format.minSimulatedAperture,
                maxAperture: format.maxSimulatedAperture,
                isRecording: movieOutput?.isRecording ?? false
            )
            switch decision {
            case .apply(let clamped):
                videoInput.simulatedAperture = clamped
            case .blockedWhileRecording:
                if warning == nil {
                    warning = "Simulated Aperture was not modified because movie recording is active."
                }
            case .invalidBounds:
                break
            }
        }

        func setMovieCinematicMetadata(enabled: Bool, restoreAutoAdjust: Bool? = nil) {
            #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
            if #available(iOS 27.0, *),
               let movieOutput,
               session.outputs.contains(movieOutput),
               !movieOutput.isRecording {
                if enabled {
                    let canEnable = CinematicMetadataRuntimePolicy.canEnableEditableMetadata(
                        sdkSupportsIOS27APIs: Self.isEditableCinematicMetadataAPIAvailableInSDK,
                        runtimeOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                        captureMode: .cinematic,
                        movieOutputSupportsMetadata: movieOutput.isCinematicVideoMetadataCaptureSupported,
                        isRecording: movieOutput.isRecording
                    )
                    if canEnable {
                        movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled = false
                        movieOutput.isCinematicVideoMetadataCaptureEnabled = true
                    }
                } else {
                    if movieOutput.isCinematicVideoMetadataCaptureEnabled {
                        movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled = false
                        movieOutput.isCinematicVideoMetadataCaptureEnabled = false
                    }
                }
                if let restoreAutoAdjust {
                    movieOutput.automaticallyAdjustsCinematicVideoMetadataCaptureEnabled = restoreAutoAdjust
                }
            }
            #else
            _ = enabled
            _ = restoreAutoAdjust
            #endif
        }

        // Helper to restore device + session state inside an active beginConfiguration() block.
        func rollbackHardwareAndOutputs(deviceLocked: Bool) {
            if session.outputs.contains(depthOutput) && !hadDepthOutput {
                session.removeOutput(depthOutput)
            }
            if #available(iOS 26.0, *) {
                videoInput.isCinematicVideoCaptureEnabled = false
            }
            setMovieCinematicMetadata(enabled: false)

            let restoreDevice = {
                device.activeFormat = previousFormat
                device.activeVideoMinFrameDuration = previousMinDuration
                device.activeVideoMaxFrameDuration = previousMaxDuration
                if let prevDepth = previousDepthFormat,
                   previousFormat.supportedDepthDataFormats.contains(prevDepth) {
                    device.activeDepthDataFormat = prevDepth
                } else {
                    device.activeDepthDataFormat = nil
                }
            }

            if deviceLocked {
                restoreDevice()
            } else if (try? device.lockForConfiguration()) != nil {
                defer { device.unlockForConfiguration() }
                restoreDevice()
            }

            if hadDepthOutput && !session.outputs.contains(depthOutput) && session.canAddOutput(depthOutput) {
                session.addOutput(depthOutput)
                depthOutput.connection(with: .depthData)?.isEnabled = true
            }
            if #available(iOS 26.0, *), previousCinematicEnabled,
               device.activeFormat.isCinematicVideoCaptureSupported,
               videoInput.isCinematicVideoCaptureSupported {
                videoInput.isCinematicVideoCaptureEnabled = true
                applyClampedSimulatedApertureIfAllowed(previousSimulatedAperture, for: device.activeFormat)
                #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
                setMovieCinematicMetadata(
                    enabled: previousCinematicMetadataEnabled,
                    restoreAutoAdjust: previousAutoAdjustsCinematicMetadata
                )
                #endif
            }
        }

        // 2. Atomic AVCaptureSession reconfiguration.
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .inputPriority

        // Step A: Detach mutually exclusive outputs BEFORE mutating activeFormat or enabling Cinematic.
        if targetMode != .depth, session.outputs.contains(depthOutput) {
            session.removeOutput(depthOutput)
        }
        if #available(iOS 26.0, *), targetMode != .cinematic {
            if videoInput.isCinematicVideoCaptureEnabled {
                videoInput.isCinematicVideoCaptureEnabled = false
            }
            setMovieCinematicMetadata(enabled: false)
        }

        // Step B: Ensure video data output is attached.
        if !session.outputs.contains(videoDataOutput) {
            guard session.canAddOutput(videoDataOutput) else {
                rollbackHardwareAndOutputs(deviceLocked: false)
                throw CameraEngineError.configuration("Cannot attach AVCaptureVideoDataOutput to session.")
            }
            session.addOutput(videoDataOutput)
        }

        // Step C: Apply validated format and clamped frame duration on the hardware device.
        do {
            try device.lockForConfiguration()
        } catch {
            rollbackHardwareAndOutputs(deviceLocked: false)
            throw error
        }
        defer { device.unlockForConfiguration() }

        device.activeFormat = validated.format
        device.activeVideoMinFrameDuration = validated.clampedFrameDuration
        device.activeVideoMaxFrameDuration = validated.clampedFrameDuration

        // Step D: Apply mode-specific configuration and verify actual session state.
        switch targetMode {
        case .standard:
            device.activeDepthDataFormat = nil
            setMovieCinematicMetadata(enabled: false)

        case .cinematic:
            device.activeDepthDataFormat = nil
            if #available(iOS 26.0, *) {
                if validated.format.isCinematicVideoCaptureSupported && videoInput.isCinematicVideoCaptureSupported {
                    videoInput.isCinematicVideoCaptureEnabled = true
                    applyClampedSimulatedApertureIfAllowed(validated.format.defaultSimulatedAperture, for: validated.format)
                    setMovieCinematicMetadata(enabled: true)
                } else {
                    videoInput.isCinematicVideoCaptureEnabled = false
                    setMovieCinematicMetadata(enabled: false)
                    warning = "AVCaptureDeviceInput reported Cinematic Video capture unavailable for current session outputs; reverted to Standard."
                }
            } else {
                warning = "Native Cinematic Video capture requires iOS 26.0 or newer."
            }

        case .depth:
            setMovieCinematicMetadata(enabled: false)
            let backend = AVFoundationDepthBackend(
                session: session,
                device: device,
                videoInput: videoInput,
                depthOutput: depthOutput
            )
            let outcome = DepthModeRollbackCoordinator.activateDepth(
                on: backend,
                candidateDepthFormat: validated.format.supportedDepthDataFormats.first,
                previousDepthFormat: previousDepthFormat,
                restorePreviousFormatOnFailure: {
                    // Restore previous activeFormat and timing so previousDepthFormat remains valid on the device.
                    device.activeFormat = previousFormat
                    device.activeVideoMinFrameDuration = previousMinDuration
                    device.activeVideoMaxFrameDuration = previousMaxDuration
                }
            )
            if let depthWarning = outcome.warningMessage {
                warning = depthWarning
            }
        }

        // Step E: Derive authoritative applied mode, resolution, FPS, and metadata capability
        // directly from actual post-commit session/device/runtime state.
        let actualMode = resolveActualMode(session: session, videoInput: videoInput, depthOutput: depthOutput)
        let actualDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let actualResolution = VideoResolution(width: Int(actualDims.width), height: Int(actualDims.height))
        let actualDurationSec = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        let actualFPS = (actualDurationSec.isFinite && actualDurationSec > 0)
            ? max(1, Int(round(1.0 / actualDurationSec)))
            : validated.fps
        let actualCinematicMetadataActive = resolveActualCinematicMetadataSupport(
            actualMode: actualMode,
            session: session,
            movieOutput: movieOutput
        )

        // Clamp hardware videoZoomFactor into the active mode's valid bounds immediately
        // (e.g., transitioning from Standard 6x into Cinematic 1x..3x).
        let activeZoomRange = FormatValidator.zoomRange(for: device, format: device.activeFormat, mode: actualMode)
        let clampedZoom = CinematicZoomBoundsPolicy.clampZoom(Double(device.videoZoomFactor), to: activeZoomRange)
        if abs(Double(device.videoZoomFactor) - clampedZoom) > 0.001 {
            device.videoZoomFactor = CGFloat(clampedZoom)
        }

        mode = actualMode
        revision &+= 1

        return CaptureModeTransitionResult(
            appliedMode: actualMode,
            appliedResolution: actualResolution,
            appliedFPS: actualFPS,
            revision: revision,
            warningMessage: warning,
            isCinematicMetadataSupported: actualCinematicMetadataActive
        )
    }

    private func resolveActualMode(
        session: AVCaptureSession,
        videoInput: AVCaptureDeviceInput,
        depthOutput: AVCaptureDepthDataOutput
    ) -> CaptureMode {
        if #available(iOS 26.0, *), videoInput.isCinematicVideoCaptureEnabled {
            return .cinematic
        }
        if session.outputs.contains(depthOutput),
           let conn = depthOutput.connection(with: .depthData),
           conn.isEnabled,
           videoInput.device.activeDepthDataFormat != nil {
            return .depth
        }
        return .standard
    }

    private func resolveActualCinematicMetadataSupport(
        actualMode: CaptureMode,
        session: AVCaptureSession,
        movieOutput: AVCaptureMovieFileOutput?
    ) -> Bool {
        guard actualMode == .cinematic else { return false }
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        if #available(iOS 27.0, *),
           let movieOutput,
           session.outputs.contains(movieOutput) {
            return movieOutput.isCinematicVideoMetadataCaptureSupported &&
                   movieOutput.isCinematicVideoMetadataCaptureEnabled
        }
        #else
        _ = session
        _ = movieOutput
        #endif
        return false
    }
}

private final class AVFoundationDepthBackend: DepthTransitionBackend {
    typealias DepthFormatToken = AVCaptureDevice.Format

    private let session: AVCaptureSession
    private let device: AVCaptureDevice
    private let videoInput: AVCaptureDeviceInput
    private let depthOutput: AVCaptureDepthDataOutput

    init(
        session: AVCaptureSession,
        device: AVCaptureDevice,
        videoInput: AVCaptureDeviceInput,
        depthOutput: AVCaptureDepthDataOutput
    ) {
        self.session = session
        self.device = device
        self.videoInput = videoInput
        self.depthOutput = depthOutput
    }

    var activeDepthFormat: AVCaptureDevice.Format? {
        get { device.activeDepthDataFormat }
        set { device.activeDepthDataFormat = newValue }
    }

    var isDepthOutputAttached: Bool {
        session.outputs.contains(depthOutput)
    }

    var isCinematicEnabled: Bool {
        get {
            if #available(iOS 26.0, *) {
                return videoInput.isCinematicVideoCaptureEnabled
            }
            return false
        }
        set {
            if #available(iOS 26.0, *) {
                videoInput.isCinematicVideoCaptureEnabled = newValue
            }
        }
    }

    func canAddDepthOutput() -> Bool {
        session.canAddOutput(depthOutput)
    }

    func addDepthOutput() {
        session.addOutput(depthOutput)
    }

    func removeDepthOutput() {
        session.removeOutput(depthOutput)
    }

    func enableDepthConnection() -> Bool {
        guard let conn = depthOutput.connection(with: .depthData) else { return false }
        conn.isEnabled = true
        return conn.isEnabled
    }

    func isDepthFormatCompatibleWithCurrentFormat(_ format: AVCaptureDevice.Format) -> Bool {
        device.activeFormat.supportedDepthDataFormats.contains(format)
    }
}
