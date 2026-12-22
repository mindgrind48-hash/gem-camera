import CoreMedia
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

    func testSupportedStandardFrameRatesRespectsCinematicBoundsOnly() {
        // Requirement 8.4: Cinematic FPS values come strictly from the Cinematic-specific range.
        let rates = FormatValidator.supportedStandardFrameRates(minFrameRate: 24.0, maxFrameRate: 29.97)
        XCTAssertEqual(rates, [24, 25, 30])
        XCTAssertFalse(rates.contains(60))
        XCTAssertFalse(rates.contains(120))

        XCTAssertTrue(FormatValidator.supportedStandardFrameRates(minFrameRate: 0, maxFrameRate: 0).isEmpty)
    }

    func testClampFrameDurationAndResolvedFPSStayConsistent() {
        let minDur = CMTime(value: 100, timescale: 2997) // ~29.97 fps max
        let maxDur = CMTime(value: 1, timescale: 24)      // 24 fps min

        let clamped30 = FormatValidator.clampFrameDuration(targetFPS: 30, minFrameDuration: minDur, maxFrameDuration: maxDur)
        XCTAssertEqual(CMTimeCompare(clamped30, minDur), 0)
        XCTAssertEqual(FormatValidator.resolvedFPS(for: clamped30, fallback: 30), 30)

        let clamped60 = FormatValidator.clampFrameDuration(targetFPS: 60, minFrameDuration: minDur, maxFrameDuration: maxDur)
        XCTAssertEqual(CMTimeCompare(clamped60, minDur), 0)
        XCTAssertEqual(FormatValidator.resolvedFPS(for: clamped60, fallback: 60), 30)

        let clamped24 = FormatValidator.clampFrameDuration(targetFPS: 24, minFrameDuration: minDur, maxFrameDuration: maxDur)
        XCTAssertEqual(CMTimeCompare(clamped24, maxDur), 0)
        XCTAssertEqual(FormatValidator.resolvedFPS(for: clamped24, fallback: 24), 24)
    }

    func testCinematicZoomLimitsAppliedAndRestoredAcrossModeTransitions() {
        // Requirement 8.7: Cinematic mode uses videoMinZoomFactorForCinematicVideo...videoMaxZoomFactorForCinematicVideo.
        let cinematicRange = CinematicZoomBoundsPolicy.resolveZoomRange(
            mode: .cinematic,
            deviceMinZoom: 0.5,
            deviceMaxZoom: 15.0,
            cinematicMinZoom: 1.0,
            cinematicMaxZoom: 3.0
        )
        XCTAssertEqual(cinematicRange, 1.0...3.0)
        XCTAssertEqual(CinematicZoomBoundsPolicy.clampZoom(0.5, to: cinematicRange), 1.0)
        XCTAssertEqual(CinematicZoomBoundsPolicy.clampZoom(8.0, to: cinematicRange), 3.0)

        // Requirement 8.8: Switching back to Standard or Depth restores ordinary zoom limits.
        let standardRange = CinematicZoomBoundsPolicy.resolveZoomRange(
            mode: .standard,
            deviceMinZoom: 0.5,
            deviceMaxZoom: 25.0,
            cinematicMinZoom: 1.0,
            cinematicMaxZoom: 3.0
        )
        XCTAssertEqual(standardRange, 0.5...15.0)

        let depthRange = CinematicZoomBoundsPolicy.resolveZoomRange(
            mode: .depth,
            deviceMinZoom: 0.5,
            deviceMaxZoom: 12.0,
            cinematicMinZoom: 1.0,
            cinematicMaxZoom: 3.0
        )
        XCTAssertEqual(depthRange, 0.5...12.0)
    }
}