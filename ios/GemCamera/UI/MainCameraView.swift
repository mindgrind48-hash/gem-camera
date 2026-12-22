import SwiftUI

private enum ControlDrawerTab: String, CaseIterable, Identifiable {
    case lens = "Lens"
    case exposure = "Exposure"
    case focusWB = "Focus / WB"
    case stream = "Stream"
    case audio = "Audio"

    var id: String { rawValue }
    var iconName: String {
        switch self {
        case .lens: return "camera.aperture"
        case .exposure: return "sun.max"
        case .focusWB: return "viewfinder"
        case .stream: return "antenna.radiowaves.left.and.right"
        case .audio: return "waveform"
        }
    }
}

public struct MainCameraView: View {
    @ObservedObject public var coordinator: SyncCoordinator
    @ObservedObject private var camera: CameraEngine

    @State private var activeDrawer: ControlDrawerTab? = nil
    @State private var showGrid = true
    @State private var oledDimMode = false
    @State private var focusReticlePoint: CGPoint? = nil
    @State private var focusReticleIsCinematicTracking = false

    public init(coordinator: SyncCoordinator) {
        self.coordinator = coordinator
        self.camera = coordinator.camera
    }

    public var body: some View {
        ZStack {
            GemTheme.canvasBackground.ignoresSafeArea()

            // Full-bleed live camera preview
            GeometryReader { geo in
                ZStack {
                    CameraPreviewView(
                        session: camera.session,
                        orientationDegrees: camera.orientationDegrees
                    ) { tap in
                        Task { @MainActor in
                            let isCinematic = (camera.captureMode == .cinematic)
                            let focusResult = await camera.setFocus(
                                mode: "continuousAuto",
                                pointOfInterest: tap.devicePoint,
                                cinematicStyle: .trackingStrong
                            )
                            _ = camera.setExposure(mode: "continuousAuto", pointOfInterest: tap.devicePoint)

                            if case .rejected = focusResult {
                                return
                            }

                            withAnimation(.easeOut(duration: 0.15)) {
                                focusReticleIsCinematicTracking = isCinematic
                                focusReticlePoint = tap.viewPoint
                            }
                            try? await Task.sleep(for: .milliseconds(1200))
                            withAnimation(.easeOut(duration: 0.25)) {
                                focusReticlePoint = nil
                            }
                        }
                    }

                    if showGrid {
                        RuleOfThirdsGrid()
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }

                    if let pt = focusReticlePoint {
                        RoundedRectangle(cornerRadius: focusReticleIsCinematicTracking ? 10 : 6)
                            .stroke(
                                focusReticleIsCinematicTracking ? GemTheme.accentCyan : GemTheme.accentAmber,
                                lineWidth: focusReticleIsCinematicTracking ? 2.2 : 1.8
                            )
                            .frame(width: 68, height: 68)
                            .position(x: min(max(pt.x, 34), max(34, geo.size.width - 34)),
                                      y: min(max(pt.y, 34), max(34, geo.size.height - 34)))
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            // Pro HUD Overlay
            VStack(spacing: 10) {
                topStatusBar

                if let warning = camera.warningBanner ?? camera.lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(GemTheme.accentAmber)
                        Text(warning)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(GemTheme.textPrimary)
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(GemTheme.accentAmber.opacity(0.5), lineWidth: 1))
                }

                Spacer()

                if let tab = activeDrawer {
                    controlDrawer(for: tab)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                bottomActionDock
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // OLED Battery Saver & Burn-In Prevention Shield
            if oledDimMode {
                Color.black.opacity(0.96)
                    .ignoresSafeArea()
                    .overlay(
                        VStack(spacing: 12) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.title2)
                                .foregroundStyle(GemTheme.accentCyan.opacity(0.6))
                            Text("GEM CAMERA STREAMING · OLED DIM ACTIVE")
                                .font(.caption.weight(.bold))
                                .tracking(1.5)
                                .foregroundStyle(GemTheme.textMuted)
                            Text("Double-tap anywhere to wake display")
                                .font(.caption2)
                                .foregroundStyle(GemTheme.textMuted)
                        }
                    )
                    .onTapGesture(count: 2) {
                        oledDimMode = false
                    }
            }
        }
    }

    // MARK: - Top HUD Bar

    private var topStatusBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                    Text(coordinator.transportKind.uppercased())
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(GemTheme.textPrimary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill))
                .overlay(RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill).stroke(GemTheme.borderSubtle, lineWidth: 1))

                TelemetryPill(label: "Format", value: "\(camera.selectedResolution.width)x\(camera.selectedResolution.height)")
                TelemetryPill(label: "FPS", value: String(format: "%.0f / %d", camera.actualMeasuredFPS, camera.selectedFPS), accent: GemTheme.accentCyan)
                TelemetryPill(label: "Aperture", value: apertureBadgeText, accent: camera.isSimulatedApertureSupported ? GemTheme.accentAmber : GemTheme.textSecondary)
                TelemetryPill(label: "Codec", value: "\(coordinator.selectedCodec.stringValue.uppercased()) · \(Int(coordinator.measuredBitrateKbps / 1000.0))M")
                StereoVUMeter(levels: camera.audioLevels)
                    .frame(width: 96)

                Button {
                    showGrid.toggle()
                } label: {
                    Image(systemName: showGrid ? "grid" : "grid.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(showGrid ? GemTheme.accentCyan : GemTheme.textSecondary)
                        .padding(9)
                        .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill))
                }

                Button {
                    oledDimMode = true
                } label: {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(GemTheme.textSecondary)
                        .padding(9)
                        .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill))
                }
            }
        }
    }

    private var connectionDotColor: Color {
        switch coordinator.connectionState {
        case .connected: return GemTheme.statusGreen
        case .listening: return GemTheme.accentCyan
        case .failed: return GemTheme.recordCrimson
        case .stopped: return GemTheme.textMuted
        }
    }

    private var apertureBadgeText: String {
        if camera.isSimulatedApertureSupported, let sim = camera.simulatedAperture {
            return String(format: "SIM f/%.1f", sim)
        }
        return String(format: "FIX f/%.2f", camera.physicalLensAperture)
    }

    // MARK: - Bottom Action Dock

    private var bottomActionDock: some View {
        VStack(spacing: 10) {
            // Capture Mode Selector
            HStack(spacing: 8) {
                ForEach(CaptureMode.allCases, id: \.self) { mode in
                    Button {
                        Task { _ = await camera.setCaptureMode(mode) }
                    } label: {
                        Text(mode.title.uppercased())
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                camera.captureMode == mode ? GemTheme.accentCyan : GemTheme.panelSurface,
                                in: Capsule()
                            )
                            .foregroundStyle(camera.captureMode == mode ? Color.black : GemTheme.textSecondary)
                    }
                    .disabled(camera.isRecordingLocal)
                    .opacity(camera.isRecordingLocal && camera.captureMode != mode ? 0.45 : 1.0)
                }
                Spacer()
                if camera.hasTorch {
                    Button {
                        camera.setTorch(enabled: !camera.torchEnabled)
                    } label: {
                        Image(systemName: camera.torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(camera.torchEnabled ? GemTheme.accentAmber : GemTheme.textSecondary)
                            .padding(8)
                            .background(GemTheme.panelSurface, in: Circle())
                    }
                }
                Button {
                    let shouldStart = !camera.isRecordingLocal
                    Task { _ = await camera.toggleLocalRecording(start: shouldStart) }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 2.5)
                            .frame(width: 40, height: 40)
                        if camera.isRecordingLocal {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(GemTheme.recordCrimson)
                                .frame(width: 16, height: 16)
                        } else {
                            Circle()
                                .fill(GemTheme.recordCrimson)
                                .frame(width: 30, height: 30)
                        }
                    }
                }
            }

            // Drawer Tab Selector Bar
            HStack(spacing: 6) {
                ForEach(ControlDrawerTab.allCases) { tab in
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            activeDrawer = (activeDrawer == tab) ? nil : tab
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: tab.iconName)
                                .font(.system(size: 14, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            activeDrawer == tab ? GemTheme.accentCyan.opacity(0.22) : GemTheme.panelSurface,
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .foregroundStyle(activeDrawer == tab ? GemTheme.accentCyan : GemTheme.textSecondary)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(activeDrawer == tab ? GemTheme.accentCyan : GemTheme.borderSubtle, lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Collapsible Pro Control Drawers

    @ViewBuilder
    private func controlDrawer(for tab: ControlDrawerTab) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch tab {
            case .lens:
                lensDrawer
            case .exposure:
                exposureDrawer
            case .focusWB:
                focusAndWBDrawer
            case .stream:
                streamDrawer
            case .audio:
                audioDrawer
            }
        }
        .padding(14)
        .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusCard))
        .overlay(
            RoundedRectangle(cornerRadius: GemTheme.cornerRadiusCard)
                .stroke(GemTheme.borderSubtle, lineWidth: 1)
        )
    }

    private var lensDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(camera.availableCameras) { cam in
                        Button {
                            Task { _ = await camera.selectCamera(id: cam.id) }
                        } label: {
                            Text(cam.name)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    camera.activeCameraId == cam.id ? GemTheme.accentCyan : GemTheme.elevatedSurface,
                                    in: Capsule()
                                )
                                .foregroundStyle(camera.activeCameraId == cam.id ? .black : GemTheme.textPrimary)
                        }
                        .disabled(camera.isRecordingLocal)
                        .opacity(camera.isRecordingLocal && camera.activeCameraId != cam.id ? 0.45 : 1.0)
                    }
                }
            }

            ProSliderRow(
                title: camera.captureMode == .cinematic
                    ? String(format: "Zoom (Cinematic %.1fx–%.1fx)", camera.zoomRange.lowerBound, camera.zoomRange.upperBound)
                    : "Zoom",
                valueLabel: String(format: "%.2fx", camera.zoomFactor),
                value: Binding(get: { camera.zoomFactor }, set: { _ = camera.setZoom($0) }),
                range: camera.zoomRange
            )

            if camera.isSimulatedApertureSupported, let apRange = camera.simulatedApertureRange {
                ProSliderRow(
                    title: camera.isRecordingLocal ? "Simulated Aperture (Locked While Recording)" : "Simulated Aperture (Cinematic)",
                    valueLabel: String(format: "f/%.1f", camera.simulatedAperture ?? apRange.lowerBound),
                    value: Binding(
                        get: { Double(camera.simulatedAperture ?? apRange.lowerBound) },
                        set: { _ = camera.setSimulatedAperture(Float($0)) }
                    ),
                    range: Double(apRange.lowerBound)...Double(apRange.upperBound)
                )
                .disabled(camera.isRecordingLocal)
                .opacity(camera.isRecordingLocal ? 0.5 : 1.0)
            } else {
                Text("Optical Aperture: f/\(String(format: "%.2f", camera.physicalLensAperture)) (Hardware Fixed — Switch to Cinematic for Simulated Aperture)")
                    .font(.caption2)
                    .foregroundStyle(GemTheme.textMuted)
            }

            HStack {
                Text("Stabilization").font(.caption.weight(.semibold))
                Spacer()
                Picker("Stabilization", selection: Binding(get: { camera.stabilizationMode }, set: { camera.setStabilization($0) })) {
                    ForEach(camera.availableStabilizationModes, id: \.self) { mode in
                        Text(mode).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }
        }
    }

    private var exposureDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if camera.supportsCustomExposure {
                ProSliderRow(
                    title: "ISO",
                    valueLabel: String(format: "%.0f", camera.iso),
                    value: Binding(
                        get: { Double(camera.iso) },
                        set: { _ = camera.setExposure(mode: "custom", iso: Float($0), durationSeconds: camera.exposureDurationSeconds) }
                    ),
                    range: Double(camera.isoRange.lowerBound)...Double(camera.isoRange.upperBound),
                    isAuto: camera.exposureMode != "custom",
                    onToggleAuto: {
                        let next = camera.exposureMode == "custom" ? "continuousAuto" : "custom"
                        _ = camera.setExposure(mode: next, iso: camera.iso, durationSeconds: camera.exposureDurationSeconds)
                    }
                )

                ProSliderRow(
                    title: "Shutter",
                    valueLabel: shutterLabel(camera.exposureDurationSeconds),
                    value: Binding(
                        get: { camera.exposureDurationSeconds },
                        set: { _ = camera.setExposure(mode: "custom", iso: camera.iso, durationSeconds: $0) }
                    ),
                    range: camera.exposureDurationRange
                )
            } else {
                Text("Custom ISO/shutter is unsupported on the active camera.")
                    .font(.caption2)
                    .foregroundStyle(GemTheme.textMuted)
            }

            ProSliderRow(
                title: "EV Bias (Auto)",
                valueLabel: String(format: "%+.1f EV", camera.exposureBias),
                value: Binding(
                    get: { Double(camera.exposureBias) },
                    set: { _ = camera.setExposure(mode: "continuousAuto", bias: Float($0)) }
                ),
                range: Double(camera.exposureBiasRange.lowerBound)...Double(camera.exposureBiasRange.upperBound)
            )
        }
    }

    private var focusAndWBDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if camera.captureMode == .cinematic {
                VStack(alignment: .leading, spacing: 4) {
                    Text(camera.activeFocusSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(GemTheme.accentCyan)
                    Text("Tap a subject in the preview to engage Cinematic strong subject tracking. Manual focus controls are disabled while Cinematic capture is active.")
                        .font(.caption2)
                        .foregroundStyle(GemTheme.textSecondary)
                }
            } else if camera.supportsManualFocus {
                ProSliderRow(
                    title: "Focus Position",
                    valueLabel: String(format: "%.2f", camera.lensPosition),
                    value: Binding(
                        get: { Double(camera.lensPosition) },
                        set: { value in
                            Task { _ = await camera.setFocus(mode: "locked", lensPosition: Float(value)) }
                        }
                    ),
                    range: 0.0...1.0,
                    isAuto: camera.focusMode != "locked",
                    onToggleAuto: {
                        let next = camera.focusMode == "locked" ? "continuousAuto" : "locked"
                        let currentPos = camera.lensPosition
                        Task { _ = await camera.setFocus(mode: next, lensPosition: next == "locked" ? currentPos : nil) }
                    }
                )
            } else {
                Text("Manual lens position is restricted on virtual multi-cam; select a discrete lens for manual focus.")
                    .font(.caption2)
                    .foregroundStyle(GemTheme.textMuted)
            }

            ProSliderRow(
                title: "White Balance",
                valueLabel: "\(Int(camera.temperatureKelvin))K",
                value: Binding(
                    get: { Double(camera.temperatureKelvin) },
                    set: { camera.setWhiteBalance(mode: "locked", temperatureKelvin: Float($0), tint: camera.tint) }
                ),
                range: 2500...10000,
                isAuto: camera.whiteBalanceMode != "locked",
                onToggleAuto: {
                    let next = camera.whiteBalanceMode == "locked" ? "continuousAuto" : "locked"
                    camera.setWhiteBalance(mode: next, temperatureKelvin: camera.temperatureKelvin, tint: camera.tint)
                }
            )

            ProSliderRow(
                title: "Tint",
                valueLabel: String(format: "%+.0f", camera.tint),
                value: Binding(
                    get: { Double(camera.tint) },
                    set: { camera.setWhiteBalance(mode: "locked", temperatureKelvin: camera.temperatureKelvin, tint: Float($0)) }
                ),
                range: -150...150
            )
        }
    }

    private var streamDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if camera.isRecordingLocal {
                Text("Resolution, frame rate, lens, and mode changes are locked while recording is active.")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(GemTheme.accentAmber)
            }

            HStack {
                Text("Resolution").font(.caption.weight(.semibold))
                Spacer()
                Picker("Resolution", selection: Binding(
                    get: { camera.selectedResolution },
                    set: { res in Task { _ = await camera.setFormat(resolution: res, fps: camera.selectedFPS) } }
                )) {
                    ForEach(camera.availableResolutions, id: \.self) { res in
                        Text(res.label).tag(res)
                    }
                }
                .pickerStyle(.menu)
                .disabled(camera.isRecordingLocal)
            }

            HStack {
                Text("Frame Rate").font(.caption.weight(.semibold))
                Spacer()
                Picker("FPS", selection: Binding(
                    get: { camera.selectedFPS },
                    set: { fps in Task { _ = await camera.setFrameRate(fps) } }
                )) {
                    ForEach(camera.availableFrameRates, id: \.self) { fps in
                        Text("\(fps) fps").tag(fps)
                    }
                }
                .pickerStyle(.menu)
                .disabled(camera.isRecordingLocal)
            }

            HStack {
                Text("Codec").font(.caption.weight(.semibold))
                Spacer()
                Picker("Codec", selection: Binding(
                    get: { coordinator.selectedCodec },
                    set: { coordinator.setCodec($0) }
                )) {
                    Text("HEVC (H.265)").tag(WireVideoCodec.hevc)
                    Text("H.264").tag(WireVideoCodec.h264)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 210)
            }

            ProSliderRow(
                title: "Target Bitrate",
                valueLabel: "\(coordinator.targetBitrateKbps / 1000) Mbps",
                value: Binding(
                    get: { Double(coordinator.targetBitrateKbps) },
                    set: { coordinator.setCodec(coordinator.selectedCodec, bitrateKbps: Int($0)) }
                ),
                range: 4_000...60_000
            )

            Text("Peer: \(coordinator.peerName) · TCP :\(GemProtocolConstants.defaultTCPPort)")
                .font(.caption2)
                .foregroundStyle(GemTheme.textMuted)
        }
    }

    private var audioDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !camera.isAudioAttached {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill")
                        .foregroundStyle(GemTheme.accentAmber)
                    Text(camera.audioErrorMessage ?? "Microphone unavailable — operating in video-only mode.")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(GemTheme.accentAmber)
                }
            }
            HStack {
                Text("Microphone").font(.caption.weight(.semibold))
                Spacer()
                Picker("Microphone", selection: Binding(
                    get: { camera.activeMicrophoneId },
                    set: { camera.selectMicrophone(id: $0) }
                )) {
                    ForEach(camera.availableAudioInputs) { mic in
                        Text(mic.name).tag(mic.id)
                    }
                }
                .pickerStyle(.menu)
            }

            StereoVUMeter(levels: camera.audioLevels)
                .frame(height: 34)

            HStack {
                Text(String(format: "L: %.1f dBFS (Pk %.1f)", camera.audioLevels.leftRmsDbfs, camera.audioLevels.leftPeakDbfs))
                Spacer()
                Text(String(format: "R: %.1f dBFS (Pk %.1f)", camera.audioLevels.rightRmsDbfs, camera.audioLevels.rightPeakDbfs))
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(GemTheme.textSecondary)
        }
    }

    private func shutterLabel(_ seconds: Double) -> String {
        guard seconds > 0 else { return "Auto" }
        if seconds < 0.5 {
            return "1/\(Int(round(1.0 / seconds)))s"
        }
        return String(format: "%.2fs", seconds)
    }
}

private struct RuleOfThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for i in 1...2 {
            let x = rect.width * CGFloat(i) / 3.0
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            let y = rect.height * CGFloat(i) / 3.0
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}
