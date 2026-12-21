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
}
