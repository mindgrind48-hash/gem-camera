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
        let badMagic = Data(repeating: 0x00, count: 16)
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

    func testCapabilityManifestJSONReportsStandardAndCinematicFPSSeparately() throws {
        // Requirement 8.5: Capability JSON reports Standard/Depth fps and cinematicFps separately.
        let fmt = CameraFormatCapability(
            width: 3840,
            height: 2160,
            fps: [24, 25, 30, 60, 120],
            cinematicFps: [24, 25, 30],
            supportsCinematic: true,
            supportsDepth: false,
            minSimulatedAperture: 2.0,
            maxSimulatedAperture: 16.0,
            defaultSimulatedAperture: 2.8,
            cinematicMinZoom: 1.0,
            cinematicMaxZoom: 3.0,
            minISO: 50,
            maxISO: 3200,
            minExposureDurationSeconds: 1.0 / 8000.0,
            maxExposureDurationSeconds: 1.0 / 24.0,
            stabilizationModes: ["off", "standard", "cinematic"]
        )
        let camera = CameraCapability(
            id: "back-wide",
            name: "Back Wide",
            deviceType: "AVCaptureDeviceTypeBuiltInWideAngleCamera",
            position: "back",
            physicalLensAperture: 1.78,
            minimumZoom: 1.0,
            maximumZoom: 15.0,
            switchOverZoomFactors: [],
            hasTorch: true,
            supportsManualFocus: true,
            supportsCustomExposure: true,
            supportsLockedWhiteBalance: true,
            formats: [fmt]
        )
        let manifest = CapabilityManifest(protocolVersion: 1, cameras: [camera], audioInputs: [])

        let encoded = try JSONEncoder().encode(manifest)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"fps\":[24,25,30,60,120]"))
        XCTAssertTrue(jsonString.contains("\"cinematicFps\":[24,25,30]"))
        XCTAssertTrue(jsonString.contains("\"cinematicMinZoom\":1"))
        XCTAssertTrue(jsonString.contains("\"cinematicMaxZoom\":3"))

        let decoded = try JSONDecoder().decode(CapabilityManifest.self, from: encoded)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.cameras.first?.formats.first?.fps, [24, 25, 30, 60, 120])
        XCTAssertEqual(decoded.cameras.first?.formats.first?.cinematicFps, [24, 25, 30])
        XCTAssertEqual(decoded.cameras.first?.formats.first?.cinematicMinZoom, 1.0)
        XCTAssertEqual(decoded.cameras.first?.formats.first?.cinematicMaxZoom, 3.0)

        // Backwards compatibility: legacy JSON without cinematicFps / cinematicMinZoom decodes cleanly.
        let legacyJSON = """
        {
          "width": 1920,
          "height": 1080,
          "fps": [30, 60],
          "supportsCinematic": false,
          "supportsDepth": true,
          "minISO": 50,
          "maxISO": 1600,
          "minExposureDurationSeconds": 0.000125,
          "maxExposureDurationSeconds": 0.033,
          "stabilizationModes": ["off", "standard"]
        }
        """
        let legacyDecoded = try JSONDecoder().decode(CameraFormatCapability.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.fps, [30, 60])
        XCTAssertEqual(legacyDecoded.cinematicFps, [])
        XCTAssertNil(legacyDecoded.cinematicMinZoom)
        XCTAssertNil(legacyDecoded.cinematicMaxZoom)
    }
}