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
    public private(set) var mode: CaptureMode = .standard
    public private(set) var revision: UInt64 = 0

    public init() {}

    /// Executes an atomic capture-session reconfiguration respecting Apple's AVFoundation constraints:
    /// - Captures full prior state before mutation and rolls back cleanly on any failure.
    /// - Detaches AVCaptureDepthDataOutput before enabling isCinematicVideoCaptureEnabled.
    /// - Restores previous activeDepthDataFormat if Depth mode configuration fails.
    /// - Computes appliedMode from actual post-commit session configuration so state can never diverge.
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
        var previousCinematicMetadataEnabled = false
        if #available(iOS 26.0, *) {
            previousCinematicEnabled = videoInput.isCinematicVideoCaptureEnabled
            previousSimulatedAperture = videoInput.simulatedAperture
            previousCinematicMetadataEnabled = movieOutput?.isCinematicVideoMetadataCaptureEnabled ?? false
        }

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

        // Helper to restore device + session state inside an active beginConfiguration() block.
        func rollbackHardwareAndOutputs(deviceLocked: Bool) {
            if session.outputs.contains(depthOutput) && !hadDepthOutput {
                session.removeOutput(depthOutput)
            }
            if #available(iOS 26.0, *) {
                videoInput.isCinematicVideoCaptureEnabled = false
                if let movieOutput {
                    movieOutput.isCinematicVideoMetadataCaptureEnabled = false
                }
            }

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
                if previousSimulatedAperture > 0 {
                    videoInput.simulatedAperture = previousSimulatedAperture
                }
                if previousCinematicMetadataEnabled,
                   let movieOutput,
                   session.outputs.contains(movieOutput),
                   movieOutput.isCinematicVideoMetadataCaptureSupported {
                    movieOutput.isCinematicVideoMetadataCaptureEnabled = true
                }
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
            if let movieOutput, movieOutput.isCinematicVideoMetadataCaptureEnabled {
                movieOutput.isCinematicVideoMetadataCaptureEnabled = false
            }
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
        var cinematicMetadataSupported = false

        switch targetMode {
        case .standard:
            device.activeDepthDataFormat = nil

        case .cinematic:
            device.activeDepthDataFormat = nil
            if #available(iOS 26.0, *) {
                if validated.format.isCinematicVideoCaptureSupported && videoInput.isCinematicVideoCaptureSupported {
                    videoInput.isCinematicVideoCaptureEnabled = true
                    let defaultAperture = validated.format.defaultSimulatedAperture
                    if defaultAperture > 0 {
                        videoInput.simulatedAperture = defaultAperture
                    }
                    if let movieOutput, session.outputs.contains(movieOutput),
                       movieOutput.isCinematicVideoMetadataCaptureSupported {
                        movieOutput.isCinematicVideoMetadataCaptureEnabled = true
                        cinematicMetadataSupported = true
                    }
                } else {
                    videoInput.isCinematicVideoCaptureEnabled = false
                    warning = "AVCaptureDeviceInput reported Cinematic Video capture unavailable for current session outputs; reverted to Standard."
                }
            } else {
                warning = "Native Cinematic Video capture requires iOS 26.0 or newer."
            }

        case .depth:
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

        // Step E: Derive authoritative applied mode, resolution, and FPS directly from actual session/device state.
        let actualMode = resolveActualMode(session: session, videoInput: videoInput, depthOutput: depthOutput)
        let actualDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let actualResolution = VideoResolution(width: Int(actualDims.width), height: Int(actualDims.height))
        let actualDurationSec = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        let actualFPS = (actualDurationSec.isFinite && actualDurationSec > 0)
            ? max(1, Int(round(1.0 / actualDurationSec)))
            : validated.fps

        mode = actualMode
        revision &+= 1

        return CaptureModeTransitionResult(
            appliedMode: actualMode,
            appliedResolution: actualResolution,
            appliedFPS: actualFPS,
            revision: revision,
            warningMessage: warning,
            isCinematicMetadataSupported: cinematicMetadataSupported && actualMode == .cinematic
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
