import CoreMedia
import XCTest
@testable import GemCamera

final class CameraTransactionTests: XCTestCase {
    // MARK: - Camera Switch Transaction Tests

    private final class MockCaptureInputSession: CaptureInputSession {
        typealias InputToken = String
        var attachedInputs: [String] = []
        var rejectedInputs: Set<String> = []
        var beginCount = 0
        var commitCount = 0

        func beginConfiguration() { beginCount += 1 }
        func commitConfiguration() { commitCount += 1 }
        func containsInput(_ input: String) -> Bool { attachedInputs.contains(input) }
        func canAdd(_ input: String) -> Bool { !rejectedInputs.contains(input) && !attachedInputs.contains(input) }
        func add(_ input: String) { attachedInputs.append(input) }
        func remove(_ input: String) { attachedInputs.removeAll { $0 == input } }
    }

    func testCameraSwitchRestoresPreviousInputWhenNewInputRejected() {
        let session = MockCaptureInputSession()
        session.attachedInputs = ["rear-wide"]
        session.rejectedInputs = ["telephoto-broken"]

        XCTAssertThrowsError(
            try CameraSwitchTransaction.swapInput(
                in: session,
                previousInput: "rear-wide",
                newInput: "telephoto-broken"
            )
        ) { error in
            XCTAssertEqual(error as? CameraSwitchError, .cannotAddNewInput(restoredPrevious: true))
        }

        // Session must remain intact with the previous camera restored and balanced begin/commit calls
        XCTAssertEqual(session.attachedInputs, ["rear-wide"])
        XCTAssertEqual(session.beginCount, 1)
        XCTAssertEqual(session.commitCount, 1)
    }

    func testCameraSwitchReplacesInputOnSuccess() throws {
        let session = MockCaptureInputSession()
        session.attachedInputs = ["rear-wide"]

        let active = try CameraSwitchTransaction.swapInput(
            in: session,
            previousInput: "rear-wide",
            newInput: "front-truedepth"
        )

        XCTAssertEqual(active, "front-truedepth")
        XCTAssertEqual(session.attachedInputs, ["front-truedepth"])
        XCTAssertEqual(session.beginCount, 1)
        XCTAssertEqual(session.commitCount, 1)
    }

    // MARK: - Depth Mode Rollback & Consistency Tests

    private final class MockDepthBackend: DepthTransitionBackend {
        typealias DepthFormatToken = String
        var activeDepthFormat: String?
        var isDepthOutputAttached: Bool = false
        var isCinematicEnabled: Bool = false
        var allowAddDepthOutput: Bool = true
        var allowEnableDepthConnection: Bool = true
        var compatibleDepthFormats: Set<String> = ["depth-prev", "depth-new"]

        func canAddDepthOutput() -> Bool { allowAddDepthOutput }
        func addDepthOutput() { isDepthOutputAttached = true }
        func removeDepthOutput() { isDepthOutputAttached = false }
        func enableDepthConnection() -> Bool { allowEnableDepthConnection }
        func isDepthFormatCompatibleWithCurrentFormat(_ format: String) -> Bool {
            compatibleDepthFormats.contains(format)
        }
    }

    func testDepthFailureRestoresPreviousActiveDepthDataFormatAndActualMode() {
        let backend = MockDepthBackend()
        backend.isDepthOutputAttached = false
        backend.activeDepthFormat = "depth-prev"
        backend.allowAddDepthOutput = false // Simulate session refusing AVCaptureDepthDataOutput

        var formatRestored = false
        let outcome = DepthModeRollbackCoordinator.activateDepth(
            on: backend,
            candidateDepthFormat: "depth-new",
            previousDepthFormat: "depth-prev",
            restorePreviousFormatOnFailure: { formatRestored = true }
        )

        XCTAssertTrue(formatRestored)
        XCTAssertEqual(backend.activeDepthFormat, "depth-prev")
        XCTAssertFalse(backend.isDepthOutputAttached)
        // Reported mode MUST match actual session state (.standard since output is not attached)
        XCTAssertEqual(outcome.actualMode, .standard)
        XCTAssertNotNil(outcome.warningMessage)
    }

    func testDepthConnectionFailureRemovesAddedOutputAndRestoresPreviousFormat() {
        let backend = MockDepthBackend()
        backend.isDepthOutputAttached = false
        backend.activeDepthFormat = "depth-prev"
        backend.allowAddDepthOutput = true
        backend.allowEnableDepthConnection = false

        let outcome = DepthModeRollbackCoordinator.activateDepth(
            on: backend,
            candidateDepthFormat: "depth-new",
            previousDepthFormat: "depth-prev"
        )

        XCTAssertFalse(backend.isDepthOutputAttached)
        XCTAssertEqual(backend.activeDepthFormat, "depth-prev")
        XCTAssertEqual(outcome.actualMode, .standard)
        XCTAssertNotNil(outcome.warningMessage)
    }

    func testDepthSuccessSetsDepthFormatAndReportsDepthMode() {
        let backend = MockDepthBackend()
        let outcome = DepthModeRollbackCoordinator.activateDepth(
            on: backend,
            candidateDepthFormat: "depth-new",
            previousDepthFormat: nil
        )

        XCTAssertTrue(backend.isDepthOutputAttached)
        XCTAssertEqual(backend.activeDepthFormat, "depth-new")
        XCTAssertEqual(outcome.actualMode, .depth)
        XCTAssertNil(outcome.warningMessage)
    }

    // MARK: - VideoToolbox Helper Tests

    func testConvertLengthPrefixedToAnnexBHandlesMultiNALAndLengthSizes() {
        // 4-byte length prefix with 2 NAL units
        var avcc = Data()
        avcc.append(contentsOf: [0x00, 0x00, 0x00, 0x03, 0x65, 0x88, 0x84])
        avcc.append(contentsOf: [0x00, 0x00, 0x00, 0x02, 0x06, 0x05])

        let annexB4 = VideoToolboxEncoder.convertLengthPrefixedToAnnexB(avcc, nalLengthFieldSize: 4)
        let expected4 = Data([
            0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84,
            0x00, 0x00, 0x00, 0x01, 0x06, 0x05
        ])
        XCTAssertEqual(annexB4, expected4)

        // 2-byte length prefix
        let avcc2 = Data([0x00, 0x02, 0x41, 0x9A])
        let annexB2 = VideoToolboxEncoder.convertLengthPrefixedToAnnexB(avcc2, nalLengthFieldSize: 2)
        XCTAssertEqual(annexB2, Data([0x00, 0x00, 0x00, 0x01, 0x41, 0x9A]))

        // Truncated NAL must stop safely without crashing
        let truncated = Data([0x00, 0x00, 0x00, 0x10, 0x65, 0x01])
        XCTAssertTrue(VideoToolboxEncoder.convertLengthPrefixedToAnnexB(truncated, nalLengthFieldSize: 4).isEmpty)
    }

    func testEncoderTimestampTrackerEnforcesStrictMonotonicity() {
        var tracker = EncoderTimestampTracker()
        let t1 = CMTime(value: 1_000, timescale: 1_000)
        let t2 = CMTime(value: 1_033, timescale: 1_000)

        XCTAssertEqual(tracker.validate(pts: .invalid), .dropInvalid)
        XCTAssertEqual(tracker.validate(pts: t1), .accept(pts: t1))
        XCTAssertEqual(tracker.validate(pts: t2), .accept(pts: t2))
        // Duplicate or backward timestamp requires clean session reset
        XCTAssertEqual(tracker.validate(pts: t2), .resetSessionRequired(pts: t2))
        XCTAssertEqual(tracker.validate(pts: t1), .resetSessionRequired(pts: t1))
    }

    // MARK: - Dual-SDK iOS 26 / iOS 27 Compatibility & Policy Regression Tests

    func testCinematicMetadataSDKCapabilityMatchesCompilingSDK() {
        let recorder = LocalMovieRecorder()
        #if compiler(>=6.4) && !GEM_DISABLE_IOS27_SDK_APIS
        // Requirement 8.2: Xcode 27 compiles the iOS 27 metadata implementation.
        XCTAssertTrue(CaptureModeStateMachine.isEditableCinematicMetadataAPIAvailableInSDK)
        // On Simulator (no attached Cinematic hardware), runtime support remains truthfully false.
        XCTAssertFalse(recorder.configureCinematicMetadataCapture(enabled: true))
        #else
        // Requirement 8.1: Xcode 26 compilation excludes all iOS 27-only symbols.
        XCTAssertFalse(CaptureModeStateMachine.isEditableCinematicMetadataAPIAvailableInSDK)
        XCTAssertFalse(recorder.isCinematicMetadataCaptureSupportedOnCurrentRuntime)
        XCTAssertFalse(recorder.isCinematicMetadataCaptureEnabledOnCurrentRuntime)
        XCTAssertFalse(recorder.configureCinematicMetadataCapture(enabled: true))
        #endif
    }

    func testRuntimeIOS26DevicesSkipIOS27MetadataEvenWithXcode27SDK() {
        // Requirement 8.3: Runtime iOS 26 devices must skip iOS 27 metadata features.
        XCTAssertFalse(
            CinematicMetadataRuntimePolicy.canEnableEditableMetadata(
                sdkSupportsIOS27APIs: true,
                runtimeOSMajorVersion: 26,
                captureMode: .cinematic,
                movieOutputSupportsMetadata: true,
                isRecording: false
            )
        )
        // Runtime iOS 27 device with Xcode 27 SDK, Cinematic active, hardware support, not recording -> allowed.
        XCTAssertTrue(
            CinematicMetadataRuntimePolicy.canEnableEditableMetadata(
                sdkSupportsIOS27APIs: true,
                runtimeOSMajorVersion: 27,
                captureMode: .cinematic,
                movieOutputSupportsMetadata: true,
                isRecording: false
            )
        )
        // Blocked when recording is active.
        XCTAssertFalse(
            CinematicMetadataRuntimePolicy.canEnableEditableMetadata(
                sdkSupportsIOS27APIs: true,
                runtimeOSMajorVersion: 27,
                captureMode: .cinematic,
                movieOutputSupportsMetadata: true,
                isRecording: true
            )
        )
    }

    // MARK: - Dedicated Cinematic vs. Standard Focus Operation Tests

    private final class MockFocusBackend: FocusOperationBackend {
        enum Call: Equatable {
            case lock
            case unlock
            case setFocusPointOfInterest(CGPoint)
            case setStandardContinuousAutoFocus
            case setStandardLockedFocus(Float)
            case setCinematicTrackingFocus(CGPoint, strong: Bool)
            case setCinematicFixedFocus(CGPoint, strong: Bool)
        }

        struct LockFailure: Error {}

        var isHardwareCinematicActive = false
        var isCinematicFocusAPIAvailable = true
        var supportsManualFocus = true
        var supportsContinuousAutoFocus = true
        var supportsFocusPointOfInterest = true
        var shouldFailLock = false

        private(set) var calls: [Call] = []

        func lockForConfiguration() throws {
            if shouldFailLock { throw LockFailure() }
            calls.append(.lock)
        }

        func unlockForConfiguration() {
            calls.append(.unlock)
        }

        func setFocusPointOfInterest(_ point: CGPoint) {
            calls.append(.setFocusPointOfInterest(point))
        }

        func setStandardContinuousAutoFocus() {
            calls.append(.setStandardContinuousAutoFocus)
        }

        func setStandardLockedFocus(lensPosition: Float) {
            calls.append(.setStandardLockedFocus(lensPosition))
        }

        func setCinematicTrackingFocus(at point: CGPoint, strong: Bool) {
            calls.append(.setCinematicTrackingFocus(point, strong: strong))
        }

        func setCinematicFixedFocus(at point: CGPoint, strong: Bool) {
            calls.append(.setCinematicFixedFocus(point, strong: strong))
        }
    }

    func testStandardModeManualFocusUsesOrdinaryPath() {
        let backend = MockFocusBackend()
        backend.isHardwareCinematicActive = false

        let result = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "locked",
            requestedLensPosition: 1.4, // Clamps to 1.0
            pointOfInterest: nil
        )

        XCTAssertEqual(result, .appliedStandardLocked(lensPosition: 1.0))
        XCTAssertEqual(backend.calls, [.lock, .setStandardLockedFocus(1.0), .unlock])
    }

    func testStandardModeTapToFocusSetsPointAndInitiatesContinuousAutoFocus() {
        let backend = MockFocusBackend()
        backend.isHardwareCinematicActive = false
        let tap = CGPoint(x: 0.4, y: 0.6)

        let result = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: tap
        )

        XCTAssertEqual(result, .appliedStandardContinuousAuto(pointOfInterest: tap))
        // Setting focusPointOfInterest MUST be followed by setting focusMode = .continuousAutoFocus.
        XCTAssertEqual(backend.calls, [
            .lock,
            .setFocusPointOfInterest(tap),
            .setStandardContinuousAutoFocus,
            .unlock
        ])
    }

    func testCinematicModeRejectsGenericManualFocusChangesWithoutHardwareMutation() {
        let backend = MockFocusBackend()
        backend.isHardwareCinematicActive = true

        let lockedResult = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "locked",
            requestedLensPosition: 0.4,
            pointOfInterest: nil
        )
        XCTAssertFalse(lockedResult.isApplied)
        XCTAssertTrue(backend.calls.isEmpty, "No hardware focus calls may occur when manual focus is rejected in Cinematic mode.")

        // Generic continuousAuto without a tap point must NOT mutate focusMode or claim a false focus operation.
        let plainAutoResult = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: nil
        )
        XCTAssertFalse(plainAutoResult.isApplied)
        XCTAssertTrue(backend.calls.isEmpty, "No generic focusMode mutation may occur while Cinematic capture is active.")
    }

    func testCinematicPreviewTapUsesDedicatedTrackingFocusNotGenericFocusPointOfInterest() {
        let backend = MockFocusBackend()
        backend.isHardwareCinematicActive = true
        let tap = CGPoint(x: 0.35, y: 0.72)

        let result = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: tap,
            cinematicStyle: .trackingStrong
        )

        XCTAssertEqual(result, .appliedCinematicTracking(point: tap, strong: true))
        XCTAssertEqual(backend.calls, [
            .lock,
            .setCinematicTrackingFocus(tap, strong: true),
            .unlock
        ])
        // Explicitly verify generic focusPointOfInterest and focusMode were NEVER invoked.
        XCTAssertFalse(backend.calls.contains { call in
            switch call {
            case .setFocusPointOfInterest, .setStandardContinuousAutoFocus, .setStandardLockedFocus:
                return true
            default:
                return false
            }
        })
    }

    func testCinematicFixedFocusUsesDedicatedFixedFocusAPIWithoutGenericFocusModeMutation() {
        let backend = MockFocusBackend()
        backend.isHardwareCinematicActive = true
        let tap = CGPoint(x: 0.5, y: 0.5)

        let result = FocusOperationCoordinator.execute(
            on: backend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: tap,
            cinematicStyle: .fixedStrong
        )

        XCTAssertEqual(result, .appliedCinematicFixed(point: tap, strong: true))
        XCTAssertEqual(backend.calls, [
            .lock,
            .setCinematicFixedFocus(tap, strong: true),
            .unlock
        ])
    }

    func testFailedOrUnavailableFocusOperationsDoNotReportFalseSuccess() async {
        // 1. Hardware lock failure in Cinematic mode
        let lockFailBackend = MockFocusBackend()
        lockFailBackend.isHardwareCinematicActive = true
        lockFailBackend.shouldFailLock = true
        let lockFailRes = FocusOperationCoordinator.execute(
            on: lockFailBackend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: CGPoint(x: 0.5, y: 0.5)
        )
        XCTAssertFalse(lockFailRes.isApplied)
        XCTAssertTrue(lockFailBackend.calls.isEmpty)

        // 2. Cinematic focus API unavailable
        let noAPIBackend = MockFocusBackend()
        noAPIBackend.isHardwareCinematicActive = true
        noAPIBackend.isCinematicFocusAPIAvailable = false
        let noAPIRes = FocusOperationCoordinator.execute(
            on: noAPIBackend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: CGPoint(x: 0.5, y: 0.5)
        )
        XCTAssertFalse(noAPIRes.isApplied)
        XCTAssertTrue(noAPIBackend.calls.isEmpty)

        // 3. Non-finite tap coordinates
        let nanBackend = MockFocusBackend()
        nanBackend.isHardwareCinematicActive = true
        let nanRes = FocusOperationCoordinator.execute(
            on: nanBackend,
            requestedMode: "continuousAuto",
            requestedLensPosition: nil,
            pointOfInterest: CGPoint(x: CGFloat.nan, y: 0.5)
        )
        XCTAssertFalse(nanRes.isApplied)
        XCTAssertTrue(nanBackend.calls.isEmpty)

        // 4. CameraEngine without an active camera input must reject instead of claiming success
        let engineResult = await MainActor.run {
            CameraEngine()
        }
        let opResult = await engineResult.setFocus(
            mode: "continuousAuto",
            pointOfInterest: CGPoint(x: 0.5, y: 0.5)
        )
        if case .rejected = opResult {
            // Expected: no camera input configured on simulator
        } else {
            XCTFail("Expected setFocus to reject when no camera input is active, got \(opResult)")
        }
    }

    func testRecordingTransitionPolicyBlocksAllUnsafeMutationsDuringRecording() {
        // Requirement 8.9: Recording-state restrictions prevent invalid camera reconfiguration.
        for operation in RestrictedRecordingOperation.allCases {
            let whileRecording = RecordingTransitionPolicy.evaluate(operation: operation, isRecording: true)
            if case .reject(let reason) = whileRecording {
                XCTAssertFalse(reason.isEmpty)
            } else {
                XCTFail("Expected \(operation) to be rejected while recording.")
            }

            XCTAssertEqual(
                RecordingTransitionPolicy.evaluate(operation: operation, isRecording: false),
                .allow
            )
        }
    }

    func testSimulatedAperturePolicyClampsAndBlocksWhileRecording() {
        // Requirement 8.10: Simulated aperture clamping & recording lockout.
        XCTAssertEqual(
            CinematicSimulatedAperturePolicy.evaluate(requested: 1.0, minAperture: 2.0, maxAperture: 16.0, isRecording: false),
            .apply(2.0)
        )
        XCTAssertEqual(
            CinematicSimulatedAperturePolicy.evaluate(requested: 22.0, minAperture: 2.0, maxAperture: 16.0, isRecording: false),
            .apply(16.0)
        )
        XCTAssertEqual(
            CinematicSimulatedAperturePolicy.evaluate(requested: 4.5, minAperture: 2.0, maxAperture: 16.0, isRecording: false),
            .apply(4.5)
        )
        XCTAssertEqual(
            CinematicSimulatedAperturePolicy.evaluate(requested: 2.8, minAperture: 0.0, maxAperture: 16.0, isRecording: false),
            .invalidBounds
        )
        XCTAssertEqual(
            CinematicSimulatedAperturePolicy.evaluate(requested: 2.8, minAperture: 2.0, maxAperture: 16.0, isRecording: true),
            .blockedWhileRecording
        )
    }

    func testCinematicModeTakesPrecedenceInActualModeInspection() {
        let backend = MockDepthBackend()
        backend.isCinematicEnabled = true
        backend.isDepthOutputAttached = false
        backend.activeDepthFormat = nil

        XCTAssertEqual(DepthModeRollbackCoordinator.inspectActualMode(backend), .cinematic)
    }
}