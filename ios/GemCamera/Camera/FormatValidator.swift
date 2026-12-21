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

    public static func supportedStandardFrameRates(for format: AVCaptureDevice.Format) -> [Int] {
        var supported = Set<Int>()
        for range in format.videoSupportedFrameRateRanges {
            for fps in standardFrameRateCandidates {
                let target = Double(fps)
                if target >= (range.minFrameRate - frameRateTolerance) &&
                   target <= (range.maxFrameRate + frameRateTolerance) {
                    supported.insert(fps)
                }
            }
        }
        return supported.sorted()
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
            for fps in supportedStandardFrameRates(for: format) {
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

            for range in format.videoSupportedFrameRateRanges {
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
        return ValidatedFormat(
            format: format,
            resolution: VideoResolution(width: chosen.width, height: chosen.height),
            fps: fps,
            matchedRange: range,
            clampedFrameDuration: clampedDuration
        )
    }

    public static func clampFrameDuration(targetFPS: Int, within range: AVFrameRateRange) -> CMTime {
        let requested = CMTime(value: 1, timescale: CMTimeScale(max(1, targetFPS)))
        if CMTimeCompare(requested, range.minFrameDuration) < 0 {
            return range.minFrameDuration
        }
        if CMTimeCompare(requested, range.maxFrameDuration) > 0 {
            return range.maxFrameDuration
        }
        return requested
    }
}
