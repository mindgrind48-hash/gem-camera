import XCTest
@testable import GemCamera

final class FormatValidatorTests: XCTestCase {
    private let sampleDescriptors: [FormatDescriptor] = [
        FormatDescriptor(index: 0, width: 3840, height: 2160, minFrameRate: 1, maxFrameRate: 60, supportsCinematic: false, supportsDepth: false),
        FormatDescriptor(index: 1, width: 3840, height: 2160, minFrameRate: 1, maxFrameRate: 30, supportsCinematic: true, supportsDepth: false),
        FormatDescriptor(index: 2, width: 1920, height: 1080, minFrameRate: 1, maxFrameRate: 120, supportsCinematic: false, supportsDepth: false),
        FormatDescriptor(index: 3, width: 1920, height: 1080, minFrameRate: 1, maxFrameRate: 30, supportsCinematic: false, supportsDepth: true),
        FormatDescriptor(index: 4, width: 4032, height: 3024, minFrameRate: 1, maxFrameRate: 30, supportsCinematic: false, supportsDepth: false)
    ]

    func testCinematicSelectionUsesRuntimeCapabilityFlagNotHardcodedFPS() {
        let chosen30 = FormatValidator.selectDescriptor(
            from: sampleDescriptors,
            mode: .cinematic,
            targetWidth: 3840,
            targetHeight: 2160,
            targetFPS: 30
        )
        XCTAssertEqual(chosen30?.index, 1)

        // Requesting 60 fps in Cinematic returns nil cleanly when no runtime format supports it
        let chosen60 = FormatValidator.selectDescriptor(
            from: sampleDescriptors,
            mode: .cinematic,
            targetWidth: 3840,
            targetHeight: 2160,
            targetFPS: 60
        )
        XCTAssertNil(chosen60)
    }

    func testDepthSelectionMatchesOnlyDepthCapableFormat() {
        let chosen = FormatValidator.selectDescriptor(
            from: sampleDescriptors,
            mode: .depth,
            targetWidth: 1920,
            targetHeight: 1080,
            targetFPS: 30
        )
        XCTAssertEqual(chosen?.index, 3)
    }

    func testPrefers16x9Over4x3WhenResolutionUnspecified() {
        let chosen = FormatValidator.selectDescriptor(
            from: sampleDescriptors,
            mode: .standard,
            targetWidth: nil,
            targetHeight: nil,
            targetFPS: 30
        )
        XCTAssertEqual(chosen?.width, 3840)
        XCTAssertEqual(chosen?.height, 2160)
    }

    func testToleratesNTSCMaxFrameRateFor30FPS() {
        let ntscFormat = [
            FormatDescriptor(index: 0, width: 3840, height: 2160, minFrameRate: 1, maxFrameRate: 29.97, supportsCinematic: true, supportsDepth: false)
        ]
        let chosen = FormatValidator.selectDescriptor(
            from: ntscFormat,
            mode: .cinematic,
            targetWidth: 3840,
            targetHeight: 2160,
            targetFPS: 30
        )
        XCTAssertNotNil(chosen)
    }
}
