import AVFoundation
import Foundation

public struct AudioInputCapability: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let portType: String
    public let polarPatterns: [String]

    public init(id: String, name: String, portType: String, polarPatterns: [String]) {
        self.id = id
        self.name = name
        self.portType = portType
        self.polarPatterns = polarPatterns
    }
}

public struct CameraFormatCapability: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    /// Ordinary Standard / Depth supported frame rates (`videoSupportedFrameRateRanges`).
    public let fps: [Int]
    /// Cinematic-specific supported frame rates (`videoFrameRateRangeForCinematicVideo`),
    /// kept strictly separate so ordinary frame rates are never falsely reported as Cinematic-compatible.
    public let cinematicFps: [Int]
    public let supportsCinematic: Bool
    public let supportsDepth: Bool
    public let minSimulatedAperture: Float?
    public let maxSimulatedAperture: Float?
    public let defaultSimulatedAperture: Float?
    public let cinematicMinZoom: Double?
    public let cinematicMaxZoom: Double?
    public let minISO: Float
    public let maxISO: Float
    public let minExposureDurationSeconds: Double
    public let maxExposureDurationSeconds: Double
    public let stabilizationModes: [String]

    private enum CodingKeys: String, CodingKey {
        case width, height, fps, cinematicFps, supportsCinematic, supportsDepth
        case minSimulatedAperture, maxSimulatedAperture, defaultSimulatedAperture
        case cinematicMinZoom, cinematicMaxZoom
        case minISO, maxISO, minExposureDurationSeconds, maxExposureDurationSeconds, stabilizationModes
    }

    public init(
        width: Int,
        height: Int,
        fps: [Int],
        cinematicFps: [Int] = [],
        supportsCinematic: Bool,
        supportsDepth: Bool,
        minSimulatedAperture: Float?,
        maxSimulatedAperture: Float?,
        defaultSimulatedAperture: Float?,
        cinematicMinZoom: Double? = nil,
        cinematicMaxZoom: Double? = nil,
        minISO: Float,
        maxISO: Float,
        minExposureDurationSeconds: Double,
        maxExposureDurationSeconds: Double,
        stabilizationModes: [String]
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.cinematicFps = cinematicFps
        self.supportsCinematic = supportsCinematic
        self.supportsDepth = supportsDepth
        self.minSimulatedAperture = minSimulatedAperture
        self.maxSimulatedAperture = maxSimulatedAperture
        self.defaultSimulatedAperture = defaultSimulatedAperture
        self.cinematicMinZoom = cinematicMinZoom
        self.cinematicMaxZoom = cinematicMaxZoom
        self.minISO = minISO
        self.maxISO = maxISO
        self.minExposureDurationSeconds = minExposureDurationSeconds
        self.maxExposureDurationSeconds = maxExposureDurationSeconds
        self.stabilizationModes = stabilizationModes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        fps = try c.decode([Int].self, forKey: .fps)
        cinematicFps = try c.decodeIfPresent([Int].self, forKey: .cinematicFps) ?? []
        supportsCinematic = try c.decode(Bool.self, forKey: .supportsCinematic)
        supportsDepth = try c.decode(Bool.self, forKey: .supportsDepth)
        minSimulatedAperture = try c.decodeIfPresent(Float.self, forKey: .minSimulatedAperture)
        maxSimulatedAperture = try c.decodeIfPresent(Float.self, forKey: .maxSimulatedAperture)
        defaultSimulatedAperture = try c.decodeIfPresent(Float.self, forKey: .defaultSimulatedAperture)
        cinematicMinZoom = try c.decodeIfPresent(Double.self, forKey: .cinematicMinZoom)
        cinematicMaxZoom = try c.decodeIfPresent(Double.self, forKey: .cinematicMaxZoom)
        minISO = try c.decode(Float.self, forKey: .minISO)
        maxISO = try c.decode(Float.self, forKey: .maxISO)
        minExposureDurationSeconds = try c.decode(Double.self, forKey: .minExposureDurationSeconds)
        maxExposureDurationSeconds = try c.decode(Double.self, forKey: .maxExposureDurationSeconds)
        stabilizationModes = try c.decode([String].self, forKey: .stabilizationModes)
    }
}

public struct CameraCapability: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let deviceType: String
    public let position: String
    public let physicalLensAperture: Float
    public let minimumZoom: Double
    public let maximumZoom: Double
    public let switchOverZoomFactors: [Double]
    public let hasTorch: Bool
    public let supportsManualFocus: Bool
    public let supportsCustomExposure: Bool
    public let supportsLockedWhiteBalance: Bool
    public let formats: [CameraFormatCapability]

    public init(
        id: String,
        name: String,
        deviceType: String,
        position: String,
        physicalLensAperture: Float,
        minimumZoom: Double,
        maximumZoom: Double,
        switchOverZoomFactors: [Double],
        hasTorch: Bool,
        supportsManualFocus: Bool,
        supportsCustomExposure: Bool,
        supportsLockedWhiteBalance: Bool,
        formats: [CameraFormatCapability]
    ) {
        self.id = id
        self.name = name
        self.deviceType = deviceType
        self.position = position
        self.physicalLensAperture = physicalLensAperture
        self.minimumZoom = minimumZoom
        self.maximumZoom = maximumZoom
        self.switchOverZoomFactors = switchOverZoomFactors
        self.hasTorch = hasTorch
        self.supportsManualFocus = supportsManualFocus
        self.supportsCustomExposure = supportsCustomExposure
        self.supportsLockedWhiteBalance = supportsLockedWhiteBalance
        self.formats = formats
    }
}

public struct CapabilityManifest: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let cameras: [CameraCapability]
    public let audioInputs: [AudioInputCapability]

    public init(protocolVersion: Int = Int(GemProtocolConstants.protocolVersion), cameras: [CameraCapability], audioInputs: [AudioInputCapability]) {
        self.protocolVersion = protocolVersion
        self.cameras = cameras
        self.audioInputs = audioInputs
    }

    public static func discoverVideoDevices() -> [AVCaptureDevice] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualWideCamera,
            .builtInDualCamera,
            .builtInWideAngleCamera,
            .builtInUltraWideCamera,
            .builtInTelephotoCamera,
            .builtInTrueDepthCamera
        ]
        if #available(iOS 17.0, *) {
            deviceTypes.append(.continuityCamera)
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return session.devices
    }

    public static func discoverAudioInputs() -> [AudioInputCapability] {
        let audioSession = AVAudioSession.sharedInstance()
        var results: [AudioInputCapability] = []

        if let inputs = audioSession.availableInputs, !inputs.isEmpty {
            for port in inputs {
                if let dataSources = port.dataSources, !dataSources.isEmpty {
                    for source in dataSources {
                        let patterns = (source.supportedPolarPatterns ?? []).map(\.rawValue)
                        results.append(AudioInputCapability(
                            id: "\(port.uid)::\(source.dataSourceID.intValue)",
                            name: "\(port.portName) — \(source.dataSourceName)",
                            portType: port.portType.rawValue,
                            polarPatterns: patterns
                        ))
                    }
                } else {
                    results.append(AudioInputCapability(
                        id: port.uid,
                        name: port.portName,
                        portType: port.portType.rawValue,
                        polarPatterns: []
                    ))
                }
            }
        }

        if results.isEmpty {
            let fallback = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices
            for mic in fallback {
                results.append(AudioInputCapability(
                    id: mic.uniqueID,
                    name: mic.localizedName,
                    portType: "BuiltInMic",
                    polarPatterns: []
                ))
            }
        }

        return results
    }

    public static func make(devices: [AVCaptureDevice] = discoverVideoDevices()) -> CapabilityManifest {
        let cameras = devices.map { device -> CameraCapability in
            let groupedFormats = summarizeFormats(for: device)
            let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
            return CameraCapability(
                id: device.uniqueID,
                name: device.localizedName,
                deviceType: device.deviceType.rawValue,
                position: device.position == .front ? "front" : (device.position == .back ? "back" : "unspecified"),
                physicalLensAperture: device.lensAperture,
                minimumZoom: Double(device.minAvailableVideoZoomFactor),
                maximumZoom: Double(min(device.maxAvailableVideoZoomFactor, CinematicZoomBoundsPolicy.defaultStandardMaxZoomCap)),
                switchOverZoomFactors: switchOvers,
                hasTorch: device.hasTorch,
                supportsManualFocus: device.isLockingFocusWithCustomLensPositionSupported,
                supportsCustomExposure: device.isExposureModeSupported(.custom),
                supportsLockedWhiteBalance: device.isWhiteBalanceModeSupported(.locked),
                formats: groupedFormats
            )
        }
        return CapabilityManifest(
            protocolVersion: Int(GemProtocolConstants.protocolVersion),
            cameras: cameras,
            audioInputs: discoverAudioInputs()
        )
    }

    private static func summarizeFormats(for device: AVCaptureDevice) -> [CameraFormatCapability] {
        struct Key: Hashable {
            let width: Int
            let height: Int
            let supportsCinematic: Bool
            let supportsDepth: Bool
        }

        var merged: [Key: CameraFormatCapability] = [:]

        for format in device.formats {
            guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let width = Int(dims.width)
            let height = Int(dims.height)
            guard width >= 640, height >= 360 else { continue }

            let standardFpsList = FormatValidator.supportedStandardFrameRates(for: format, mode: .standard)
            let cinematicFpsList = FormatValidator.supportedStandardFrameRates(for: format, mode: .cinematic)
            guard !standardFpsList.isEmpty || !cinematicFpsList.isEmpty else { continue }

            let supportsCinematic = FormatValidator.isCinematicSupported(by: format) && !cinematicFpsList.isEmpty
            let supportsDepth = !format.supportedDepthDataFormats.isEmpty
            let stabilization = FormatValidator.supportedStabilizationModes(for: format)

            let (minAp, maxAp, defAp) = FormatValidator.simulatedApertureBounds(for: format)
            var cinMinZoom: Double? = nil
            var cinMaxZoom: Double? = nil
            if supportsCinematic {
                let zoomBounds = FormatValidator.cinematicZoomBounds(for: format)
                cinMinZoom = zoomBounds.min
                cinMaxZoom = zoomBounds.max
            }

            let key = Key(width: width, height: height, supportsCinematic: supportsCinematic, supportsDepth: supportsDepth)
            if let existing = merged[key] {
                let unionStandardFps = Array(Set(existing.fps + standardFpsList)).sorted()
                let unionCinematicFps = Array(Set(existing.cinematicFps + cinematicFpsList)).sorted()
                let unionStab = Array(Set(existing.stabilizationModes + stabilization)).sorted()
                let mergedCinMinZoom: Double? = {
                    switch (existing.cinematicMinZoom, cinMinZoom) {
                    case let (a?, b?): return min(a, b)
                    case let (a?, nil): return a
                    case let (nil, b?): return b
                    default: return nil
                    }
                }()
                let mergedCinMaxZoom: Double? = {
                    switch (existing.cinematicMaxZoom, cinMaxZoom) {
                    case let (a?, b?): return max(a, b)
                    case let (a?, nil): return a
                    case let (nil, b?): return b
                    default: return nil
                    }
                }()
                merged[key] = CameraFormatCapability(
                    width: width,
                    height: height,
                    fps: unionStandardFps,
                    cinematicFps: unionCinematicFps,
                    supportsCinematic: supportsCinematic,
                    supportsDepth: supportsDepth,
                    minSimulatedAperture: existing.minSimulatedAperture ?? minAp,
                    maxSimulatedAperture: existing.maxSimulatedAperture ?? maxAp,
                    defaultSimulatedAperture: existing.defaultSimulatedAperture ?? defAp,
                    cinematicMinZoom: mergedCinMinZoom,
                    cinematicMaxZoom: mergedCinMaxZoom,
                    minISO: min(existing.minISO, format.minISO),
                    maxISO: max(existing.maxISO, format.maxISO),
                    minExposureDurationSeconds: min(existing.minExposureDurationSeconds, CMTimeGetSeconds(format.minExposureDuration)),
                    maxExposureDurationSeconds: max(existing.maxExposureDurationSeconds, CMTimeGetSeconds(format.maxExposureDuration)),
                    stabilizationModes: unionStab
                )
            } else {
                merged[key] = CameraFormatCapability(
                    width: width,
                    height: height,
                    fps: standardFpsList,
                    cinematicFps: cinematicFpsList,
                    supportsCinematic: supportsCinematic,
                    supportsDepth: supportsDepth,
                    minSimulatedAperture: minAp,
                    maxSimulatedAperture: maxAp,
                    defaultSimulatedAperture: defAp,
                    cinematicMinZoom: cinMinZoom,
                    cinematicMaxZoom: cinMaxZoom,
                    minISO: format.minISO,
                    maxISO: format.maxISO,
                    minExposureDurationSeconds: CMTimeGetSeconds(format.minExposureDuration),
                    maxExposureDurationSeconds: CMTimeGetSeconds(format.maxExposureDuration),
                    stabilizationModes: stabilization
                )
            }
        }

        return merged.values.sorted { lhs, rhs in
            if lhs.width * lhs.height != rhs.width * rhs.height {
                return lhs.width * lhs.height > rhs.width * rhs.height
            }
            return (lhs.fps.last ?? 0) > (rhs.fps.last ?? 0)
        }
    }
}