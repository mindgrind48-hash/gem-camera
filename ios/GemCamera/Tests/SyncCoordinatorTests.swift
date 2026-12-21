import XCTest
@testable import GemCamera

final class SyncCoordinatorTests: XCTestCase {
    @MainActor
    func testCommandRequestIncrementsRevisionAndClampsBitrate() async {
        let coordinator = SyncCoordinator()
        let initialRev = coordinator.stateRevision

        let req = CommandRequest(
            commandId: "cmd-1",
            baseRevision: initialRev,
            action: .setCodecAndBitrate,
            parameters: [
                "codec": .string("h264"),
                "bitrateKbps": .int(500_000) // Exceeds 100_000 cap
            ]
        )

        let ack = await coordinator.handleCommandRequest(req)
        XCTAssertEqual(ack.commandId, "cmd-1")
        XCTAssertEqual(ack.status, .clamped)
        XCTAssertEqual(coordinator.selectedCodec, .h264)
        XCTAssertEqual(coordinator.targetBitrateKbps, 100_000)
        XCTAssertGreaterThan(coordinator.stateRevision, initialRev)
    }

    @MainActor
    func testRejectsSimulatedApertureWhenNotInCinematicMode() async {
        let coordinator = SyncCoordinator()
        let req = CommandRequest(
            commandId: "cmd-ap",
            baseRevision: coordinator.stateRevision,
            action: .setSimulatedAperture,
            parameters: ["simulatedAperture": .double(2.8)]
        )

        let ack = await coordinator.handleCommandRequest(req)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertNotNil(ack.reason)
    }

    func testCommandRequestJSONRoundTrip() throws {
        let req = CommandRequest(
            commandId: "abc-123",
            baseRevision: 7,
            action: .setFormat,
            parameters: ["width": .int(3840), "height": .int(2160), "fps": .int(60)]
        )
        let data = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(CommandRequest.self, from: data)
        XCTAssertEqual(decoded, req)
    }
}
