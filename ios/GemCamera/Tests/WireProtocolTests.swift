import XCTest
@testable import GemCamera

final class WireProtocolTests: XCTestCase {
    func testPacketHeaderRoundTrip() throws {
        let header = GemPacketHeader(
            version: 1,
            packetType: .videoFrame,
            flags: GemPacketFlags.urgent.rawValue,
            payloadLength: 4096,
            sequenceNumber: 99
        )
        let encoded = header.encode()
        XCTAssertEqual(encoded.count, GemPacketHeader.byteCount)

        let decoded = try GemPacketHeader.decode(encoded)
        XCTAssertEqual(decoded, header)
    }

    func testSliceSafeDecodingWithNonZeroStartIndex() throws {
        let header = GemPacketHeader(packetType: .stateSnapshot, flags: 0, payloadLength: 128, sequenceNumber: 42)
        var prefixed = Data([0xAA, 0xBB, 0xCC, 0xDD])
        prefixed.append(header.encode())

        // Slice has startIndex == 4 (previously caused crash in Batch 2 Data.readBE)
        let slice = prefixed.dropFirst(4)
        XCTAssertEqual(slice.startIndex, 4)
        let decoded = try GemPacketHeader.decode(slice)
        XCTAssertEqual(decoded, header)
    }

    func testRejectsBadMagicAndOversizedPayload() {
        var badMagic = Data(repeating: 0x00, count: 16)
        XCTAssertThrowsError(try GemPacketHeader.decode(badMagic)) { err in
            XCTAssertEqual(err as? WireError, .badMagic)
        }

        let oversized = GemPacketHeader(
            packetType: .videoFrame,
            flags: 0,
            payloadLength: GemProtocolConstants.maxPayloadLength + 1,
            sequenceNumber: 1
        ).encode()
        XCTAssertThrowsError(try GemPacketHeader.decode(oversized)) { err in
            XCTAssertEqual(err as? WireError, .payloadTooLarge(GemProtocolConstants.maxPayloadLength + 1))
        }
    }

    func testVideoAndAudioMediaHeadersRoundTrip() throws {
        let vh = VideoFrameHeader(
            ptsMicroseconds: 123_456_789,
            durationMicroseconds: 33_333,
            codec: .hevc,
            frameFlags: [.keyframe, .parameterSetsIncluded],
            orientationDegrees: 90
        )
        let vData = vh.encode()
        XCTAssertEqual(vData.count, VideoFrameHeader.byteCount)
        XCTAssertEqual(try VideoFrameHeader.decode(vData), vh)

        let ah = AudioFrameHeader(
            ptsMicroseconds: 987_654_321,
            sampleCount: 1024,
            channels: 2,
            codec: .pcmF32LE
        )
        let aData = ah.encode()
        XCTAssertEqual(aData.count, AudioFrameHeader.byteCount)
        XCTAssertEqual(try AudioFrameHeader.decode(aData), ah)
    }

    func testDeframerHandlesFragmentedAndCoalescedStreams() throws {
        let p1Payload = Data("hello".utf8)
        let p2Payload = Data("world-12345".utf8)
        let p1 = GemPacket(
            header: GemPacketHeader(packetType: .hello, flags: 0, payloadLength: UInt32(p1Payload.count), sequenceNumber: 1),
            payload: p1Payload
        )
        let p2 = GemPacket(
            header: GemPacketHeader(packetType: .telemetry, flags: 0, payloadLength: UInt32(p2Payload.count), sequenceNumber: 2),
            payload: p2Payload
        )

        var combined = Data()
        combined.append(p1.encode())
        combined.append(p2.encode())

        var deframer = GemPacketDeframer()
        var recovered: [GemPacket] = []

        // Feed byte-by-byte to stress fragmentation handling
        for byte in combined {
            recovered.append(contentsOf: try deframer.append(Data([byte])))
        }

        XCTAssertEqual(recovered, [p1, p2])
    }

    func testStateSnapshotCarriesAudioErrorAndDiscontinuityFlag() throws {
        let snapshot = StateSnapshot(
            stateRevision: 12,
            ackCommandId: "cmd-audio",
            cameraId: "back-wide",
            captureMode: "standard",
            width: 1920,
            height: 1080,
            fps: 30,
            codec: "hevc",
            bitrateKbps: 20_000,
            zoomFactor: 1.0,
            focusMode: "continuousAuto",
            lensPosition: 0.5,
            exposureMode: "continuousAuto",
            iso: 100,
            exposureDurationSeconds: 1.0 / 60.0,
            exposureBias: 0,
            whiteBalanceMode: "continuousAuto",
            temperatureKelvin: 5200,
            tint: 0,
            physicalLensAperture: 1.78,
            simulatedAperture: nil,
            isSimulatedApertureSupported: false,
            stabilizationMode: "standard",
            torchEnabled: false,
            torchLevel: 0.5,
            orientationDegrees: 90,
            microphoneId: "",
            isAudioAttached: false,
            audioErrorMessage: "Microphone attachment failed (continuing video-only)",
            isRecordingLocal: false,
            isCinematicMetadataRecording: false,
            warningMessage: "Video-only mode active"
        )
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(StateSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertFalse(decoded.isAudioAttached)
        XCTAssertEqual(decoded.audioErrorMessage, "Microphone attachment failed (continuing video-only)")

        let vh = VideoFrameHeader(
            ptsMicroseconds: 1000,
            durationMicroseconds: 33_333,
            codec: .h264,
            frameFlags: [.keyframe, .parameterSetsIncluded, .discontinuity],
            orientationDegrees: 90
        )
        let decodedHeader = try VideoFrameHeader.decode(vh.encode())
        XCTAssertTrue(decodedHeader.frameFlags.contains(.discontinuity))
    }
}
