import AVFoundation
import Foundation

public enum CaptureMode: String, CaseIterable, Codable, Sendable {
    case standard
    case cinematic
    case depth

    public var title: String {
        switch self {
        case .standard: return "Standard"
        case .cinematic: return "Cinematic"
        case .depth: return "Depth"
        }
    }
}

public struct VideoResolution: Hashable, Codable, Sendable, Comparable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var label: String {
        switch (width, height) {
        case (3840, 2160): return "4K (3840x2160)"
        case (1920, 1080): return "1080p (1920x1080)"
        case (1280, 720): return "720p (1280x720)"
        default: return "\(width)x\(height)"
        }
    }

    public var isWidescreen16x9: Bool {
        guard height > 0 else { return false }
        let aspect = Double(width) / Double(height)
        return abs(aspect - (16.0 / 9.0)) < 0.03
    }

    public static func < (lhs: VideoResolution, rhs: VideoResolution) -> Bool {
        lhs.width * lhs.height < rhs.width * rhs.height
    }
}

/// Pure, unit-testable zoom-bounds resolver enforcing Apple's Cinematic-specific
/// zoom limits (`videoMinZoomFactorForCinematicVideo` / `videoMaxZoomFactorForCinematicVideo`)
/// while restoring ordinary device zoom limits in Standard and Depth modes.
public enum CinematicZoomBoundsPolicy {
    public static let defaultStandardMaxZoomCap: Double = 15.0

    public static func resolveZoomRange(
        mode: CaptureMode,
        deviceMinZoom: Double,
        deviceMaxZoom: Double,
        cinematicMinZoom: Double?,
        cinematicMaxZoom: Double?,
        standardMaxZoomCap: Double = defaultStandardMaxZoomCap
    ) -> ClosedRange<Double> {
        let safeDeviceMin = (deviceMinZoom.isFinite && deviceMinZoom > 0) ? deviceMinZoom : 1.0
        let safeDeviceMax = (deviceMaxZoom.isFinite && deviceMaxZoom >= safeDeviceMin) ? deviceMaxZoom : safeDeviceMin
        let ordinaryMax = min(safeDeviceMax, max(safeDeviceMin, standardMaxZoomCap))

        if mode == .cinematic,
           let cMin = cinematicMinZoom,
           let cMax = cinematicMaxZoom,
           cMin.isFinite, cMax.isFinite,
           cMin > 0, cMax >= cMin {
            let lo = max(safeDeviceMin, min(cMin, safeDeviceMax))
            let hi = min(safeDeviceMax, max(lo, cMax))
            return lo...hi
        }

        return safeDeviceMin...max(safeDeviceMin, ordinaryMax)
    }

    public static func clampZoom(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Pure metadata representation for unit testing without requiring physical AVCaptureDevice hardware.
public struct FormatDescriptor: Equatable, Sendable {
    public let index: Int
    public let width: Int
    public let height: Int
    public let minFrameRate: Double
    public let maxFrameRate: Double
    public let supportsCinematic: Bool
    public let supportsDepth: Bool
    public let prefersHardwareEncoderPixelFormat: Bool
    public let isBinned: Bool

    public init(
        index: Int,
        width: Int,
        height: Int,
        minFrameRate: Double,
        maxFrameRate: Double,
        supportsCinematic: Bool,
        supportsDepth: Bool,
        prefersHardwareEncoderPixelFormat: Bool = true,
        isBinned: Bool = false
    ) {
        self.index = index
        self.width = width
        self.height = height
        self.minFrameRate = minFrameRate
        self.maxFrameRate = maxFrameRate
        self.supportsCinematic = supportsCinematic
        self.supportsDepth = supportsDepth
        self.prefersHardwareEncoderPixelFormat = prefersHardwareEncoderPixelFormat
        self.isBinned = isBinned
    }
}

public struct ValidatedFormat {
    public let format: AVCaptureDevice.Format
    public let resolution: VideoResolution
    public let fps: Int
    public let matchedRange: AVFrameRateRange
    public let clampedFrameDuration: CMTime
}

public enum FormatValidator {
    public static let standardFrameRateCandidates: [Int] = [24, 25, 30, 48, 50, 60, 100, 120, 240]
    private static let frameRateTolerance: Double = 0.05

    public static func isCinematicSupported(by format: AVCaptureDevice.Format) -> Bool {
        if #available(iOS 26.0, *) {
            return format.isCinematicVideoCaptureSupported
        }
        return false
    }

    public static func simulatedApertureBounds(for format: AVCaptureDevice.Format) -> (min: Float?, max: Float?, defaultVal: Float?) {
        guard isCinematicSupported(by: format) else { return (nil, nil, nil) }
        if #available(iOS 26.0, *) {
            let minVal = format.minSimulatedAperture
            let maxVal = format.maxSimulatedAperture
            let defVal = format.defaultSimulatedAperture
            if minVal > 0 && maxVal >= minVal {
                return (minVal, maxVal, defVal)
            }
        }
        return (nil, nil, nil)
    }

    /// Reads Apple's iOS 26.0+ Cinematic-specific zoom bounds for a format (`videoMinZoomFactorForCinematicVideo` /
    /// `videoMaxZoomFactorForCinematicVideo`), returning `(nil, nil)` when Cinematic capture is unsupported.
    public static func cinematicZoomBounds(for format: AVCaptureDevice.Format) -> (min: Double?, max: Double?) {
        guard isCinematicSupported(by: format) else { return (nil, nil) }
        if #available(iOS 26.0, *) {
            let minZoom = Double(format.videoMinZoomFactorForCinematicVideo)
            let maxZoom = Double(format.videoMaxZoomFactorForCinematicVideo)
            if minZoom.isFinite && maxZoom.isFinite && minZoom > 0 && maxZoom >= minZoom {
                return (minZoom, maxZoom)
            }
        }
        return (nil, nil)
    }

    /// Computes the active zoom range for the given device, format, and capture mode.
    public static func zoomRange(
        for device: AVCaptureDevice,
        format: AVCaptureDevice.Format,
        mode: CaptureMode
    ) -> ClosedRange<Double> {
        var cinematicMinZoom: Double? = nil
        var cinematicMaxZoom: Double? = nil

        if mode == .cinematic {
            let bounds = cinematicZoomBounds(for: format)
            cinematicMinZoom = bounds.min
            cinematicMaxZoom = bounds.max
        }

        return CinematicZoomBoundsPolicy.resolveZoomRange(
            mode: mode,
            deviceMinZoom: Double(device.minAvailableVideoZoomFactor),
            deviceMaxZoom: Double(device.maxAvailableVideoZoomFactor),
            cinematicMinZoom: cinematicMinZoom,
            cinematicMaxZoom: cinematicMaxZoom
        )
    }

    /// Returns the valid runtime frame-rate ranges for the requested capture mode.
    /// - In `.cinematic` mode on iOS 26.0+, strictly uses Apple's `videoFrameRateRangeForCinematicVideo`
    ///   and returns `[]` if that property is `nil` so unsupported Standard-only frame rates are never exposed.
    /// - In `.standard` and `.depth` modes, returns ordinary `videoSupportedFrameRateRanges`.
    public static func frameRateRanges(for format: AVCaptureDevice.Format, mode: CaptureMode) -> [AVFrameRateRange] {
        if mode == .cinematic {
            guard isCinematicSupported(by: format) else { return [] }
            if #available(iOS 26.0, *), let cinematicRange = format.videoFrameRateRangeForCinematicVideo {
                return [cinematicRange]
            }
            return []
        }
        return format.videoSupportedFrameRateRanges
    }

    public static func supportedStandardFrameRates(for format: AVCaptureDevice.Format) -> [Int] {
        supportedStandardFrameRates(for: format, mode: .standard)
    }

    public static func supportedStandardFrameRates(for format: AVCaptureDevice.Format, mode: CaptureMode) -> [Int] {
        var supported = Set<Int>()
        for range in frameRateRanges(for: format, mode: mode) {
            for fps in supportedStandardFrameRates(minFrameRate: range.minFrameRate, maxFrameRate: range.maxFrameRate) {
                supported.insert(fps)
            }
        }
        return supported.sorted()
    }

    /// Pure, unit-testable FPS matcher for a numeric `[minFrameRate, maxFrameRate]` range.
    public static func supportedStandardFrameRates(minFrameRate: Double, maxFrameRate: Double) -> [Int] {
        guard minFrameRate.isFinite, maxFrameRate.isFinite, maxFrameRate >= minFrameRate, maxFrameRate > 0 else {
            return []
        }
        return standardFrameRateCandidates.filter { fps in
            let target = Double(fps)
            return target >= (minFrameRate - frameRateTolerance) &&
                   target <= (maxFrameRate + frameRateTolerance)
        }
    }

    public static func supportedStabilizationModes(for format: AVCaptureDevice.Format) -> [String] {
        var modes = ["off"]
        if format.isVideoStabilizationModeSupported(.standard) { modes.append("standard") }
        if format.isVideoStabilizationModeSupported(.cinematic) { modes.append("cinematic") }
        if format.isVideoStabilizationModeSupported(.cinematicExtended) { modes.append("cinematicExtended") }
        if #available(iOS 18.0, *), format.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) {
            modes.append("cinematicExtendedEnhanced")
        }
        return modes
    }

    public static func stabilizationMode(from string: String) -> AVCaptureVideoStabilizationMode {
        switch string {
        case "standard": return .standard
        case "cinematic": return .cinematic
        case "cinematicExtended": return .cinematicExtended
        case "cinematicExtendedEnhanced":
            if #available(iOS 18.0, *) { return .cinematicExtendedEnhanced }
            return .cinematicExtended
        default: return .off
        }
    }

    /// Pure runtime-driven selection on abstract descriptors (directly unit-testable on iOS Simulator).
    public static func selectDescriptor(
        from descriptors: [FormatDescriptor],
        mode: CaptureMode,
        targetWidth: Int?,
        targetHeight: Int?,
        targetFPS: Int
    ) -> FormatDescriptor? {
        let modeCompatible = descriptors.filter { desc in
            guard desc.width > 0, desc.height > 0 else { return false }
            if mode == .cinematic && !desc.supportsCinematic { return false }
            if mode == .depth && !desc.supportsDepth { return false }
            let fpsDouble = Double(targetFPS)
            return fpsDouble >= (desc.minFrameRate - frameRateTolerance) &&
                   fpsDouble <= (desc.maxFrameRate + frameRateTolerance)
        }
        guard !modeCompatible.isEmpty else { return nil }

        let resolutionFiltered: [FormatDescriptor]
        if let tw = targetWidth, let th = targetHeight {
            let exact = modeCompatible.filter { $0.width == tw && $0.height == th }
            resolutionFiltered = exact.isEmpty ? modeCompatible : exact
        } else {
            let widescreen = modeCompatible.filter { VideoResolution(width: $0.width, height: $0.height).isWidescreen16x9 }
            resolutionFiltered = widescreen.isEmpty ? modeCompatible : widescreen
        }

        return resolutionFiltered.sorted { a, b in
            if a.prefersHardwareEncoderPixelFormat != b.prefersHardwareEncoderPixelFormat {
                return a.prefersHardwareEncoderPixelFormat
            }
            if a.isBinned != b.isBinned {
                return !a.isBinned
            }
            if let tw = targetWidth, let th = targetHeight {
                let da = abs(a.width * a.height - tw * th)
                let db = abs(b.width * b.height - tw * th)
                if da != db { return da < db }
            }
            return a.width * a.height > b.width * b.height
        }.first
    }

    /// Runtime query against actual AVCaptureDevice.formats without any hardcoded FPS ceiling.
    public static func availableResolutions(for device: AVCaptureDevice, mode: CaptureMode) -> [VideoResolution] {
        var set = Set<VideoResolution>()
        for format in device.formats {
            guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { continue }
            if mode == .cinematic && !isCinematicSupported(by: format) { continue }
            if mode == .depth && format.supportedDepthDataFormats.isEmpty { continue }
            guard !supportedStandardFrameRates(for: format, mode: mode).isEmpty else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let res = VideoResolution(width: Int(dims.width), height: Int(dims.height))
            if res.width >= 1280 && res.isWidescreen16x9 {
                set.insert(res)
            }
        }
        if set.isEmpty {
            // Fallback to any non-16:9 supported format if a lens only offers 4:3 in this mode
            for format in device.formats {
                guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { continue }
                if mode == .cinematic && !isCinematicSupported(by: format) { continue }
                if mode == .depth && format.supportedDepthDataFormats.isEmpty { continue }
                guard !supportedStandardFrameRates(for: format, mode: mode).isEmpty else { continue }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                if dims.width >= 640 && dims.height >= 360 {
                    set.insert(VideoResolution(width: Int(dims.width), height: Int(dims.height)))
                }
            }
        }
        return set.sorted(by: >)
    }

    public static func availableFrameRates(
        for device: AVCaptureDevice,
        mode: CaptureMode,
        resolution: VideoResolution? = nil
    ) -> [Int] {
        var rates = Set<Int>()
        for format in device.formats {
            guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { continue }
            if mode == .cinematic && !isCinematicSupported(by: format) { continue }
            if mode == .depth && format.supportedDepthDataFormats.isEmpty { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            if let resolution, (Int(dims.width) != resolution.width || Int(dims.height) != resolution.height) {
                continue
            }
            for fps in supportedStandardFrameRates(for: format, mode: mode) {
                rates.insert(fps)
            }
        }
        return rates.sorted()
    }

    public static func bestFormat(
        for device: AVCaptureDevice,
        mode: CaptureMode,
        resolution: VideoResolution?,
        fps: Int
    ) -> ValidatedFormat? {
        var descriptors: [FormatDescriptor] = []
        var lookup: [(AVCaptureDevice.Format, AVFrameRateRange)] = []

        for format in device.formats {
            guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let prefers420 = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                              subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let supportsCinematic = isCinematicSupported(by: format)
            let supportsDepth = !format.supportedDepthDataFormats.isEmpty

            for range in frameRateRanges(for: format, mode: mode) {
                let idx = lookup.count
                lookup.append((format, range))
                descriptors.append(FormatDescriptor(
                    index: idx,
                    width: Int(dims.width),
                    height: Int(dims.height),
                    minFrameRate: range.minFrameRate,
                    maxFrameRate: range.maxFrameRate,
                    supportsCinematic: supportsCinematic,
                    supportsDepth: supportsDepth,
                    prefersHardwareEncoderPixelFormat: prefers420,
                    isBinned: format.isVideoBinned
                ))
            }
        }

        guard let chosen = selectDescriptor(
            from: descriptors,
            mode: mode,
            targetWidth: resolution?.width,
            targetHeight: resolution?.height,
            targetFPS: fps
        ) else {
            return nil
        }

        let (format, range) = lookup[chosen.index]
        let clampedDuration = clampFrameDuration(targetFPS: fps, within: range)
        let resolvedFPS = resolvedFPS(for: clampedDuration, fallback: fps)
        return ValidatedFormat(
            format: format,
            resolution: VideoResolution(width: chosen.width, height: chosen.height),
            fps: resolvedFPS,
            matchedRange: range,
            clampedFrameDuration: clampedDuration
        )
    }

    public static func clampFrameDuration(targetFPS: Int, within range: AVFrameRateRange) -> CMTime {
        clampFrameDuration(
            targetFPS: targetFPS,
            minFrameDuration: range.minFrameDuration,
            maxFrameDuration: range.maxFrameDuration
        )
    }

    /// Pure, unit-testable duration clamper ensuring frame duration stays within hardware bounds.
    public static func clampFrameDuration(
        targetFPS: Int,
        minFrameDuration: CMTime,
        maxFrameDuration: CMTime
    ) -> CMTime {
        let requested = CMTime(value: 1, timescale: CMTimeScale(max(1, targetFPS)))
        if minFrameDuration.isValid && minFrameDuration.isNumeric && CMTimeCompare(requested, minFrameDuration) < 0 {
            return minFrameDuration
        }
        if maxFrameDuration.isValid && maxFrameDuration.isNumeric && CMTimeCompare(requested, maxFrameDuration) > 0 {
            return maxFrameDuration
        }
        return requested
    }

    /// Computes a consistent integer FPS matching a clamped `CMTime` frame duration.
    public static func resolvedFPS(for frameDuration: CMTime, fallback: Int) -> Int {
        let sec = CMTimeGetSeconds(frameDuration)
        guard sec.isFinite, sec > 0 else { return max(1, fallback) }
        return max(1, Int(round(1.0 / sec)))
    }
}
