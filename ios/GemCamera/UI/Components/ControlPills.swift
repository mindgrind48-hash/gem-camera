import SwiftUI

public struct TelemetryPill: View {
    public let label: String
    public let value: String
    public var accent: Color = GemTheme.textPrimary

    public init(label: String, value: String, accent: Color = GemTheme.textPrimary) {
        self.label = label
        self.value = value
        self.accent = accent
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(GemTheme.textMuted)
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill))
        .overlay(
            RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill)
                .stroke(GemTheme.borderSubtle, lineWidth: 1)
        )
    }
}

public struct StereoVUMeter: View {
    public let levels: AudioLevelSnapshot

    public init(levels: AudioLevelSnapshot) {
        self.levels = levels
    }

    public var body: some View {
        VStack(spacing: 4) {
            meterRow(channel: "L", rms: levels.leftRmsDbfs, peak: levels.leftPeakDbfs)
            meterRow(channel: "R", rms: levels.rightRmsDbfs, peak: levels.rightPeakDbfs)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(GemTheme.panelSurface, in: RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill))
        .overlay(
            RoundedRectangle(cornerRadius: GemTheme.cornerRadiusPill)
                .stroke(GemTheme.borderSubtle, lineWidth: 1)
        )
    }

    private func meterRow(channel: String, rms: Float, peak: Float) -> some View {
        let normalized = CGFloat(max(0, min(1, (rms + 60.0) / 60.0)))
        let barColor: Color = peak > -3 ? GemTheme.recordCrimson : (peak > -12 ? GemTheme.accentAmber : GemTheme.statusGreen)
        return HStack(spacing: 6) {
            Text(channel)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(GemTheme.textMuted)
                .frame(width: 10)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(2, geo.size.width * normalized))
                }
            }
            .frame(height: 5)
        }
    }
}

public struct ProSliderRow: View {
    public let title: String
    public let valueLabel: String
    @Binding public var value: Double
    public let range: ClosedRange<Double>
    public var isAuto: Bool? = nil
    public var onToggleAuto: (() -> Void)? = nil

    public init(
        title: String,
        valueLabel: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        isAuto: Bool? = nil,
        onToggleAuto: (() -> Void)? = nil
    ) {
        self.title = title
        self.valueLabel = valueLabel
        self._value = value
        self.range = range
        self.isAuto = isAuto
        self.onToggleAuto = onToggleAuto
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(GemTheme.textPrimary)
                Spacer()
                if let isAuto, let onToggleAuto {
                    Button(isAuto ? "AUTO" : "MAN") {
                        onToggleAuto()
                    }
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isAuto ? GemTheme.accentCyan.opacity(0.22) : GemTheme.accentAmber.opacity(0.24), in: Capsule())
                    .foregroundStyle(isAuto ? GemTheme.accentCyan : GemTheme.accentAmber)
                }
                Text(valueLabel)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(GemTheme.textSecondary)
                    .frame(minWidth: 68, alignment: .trailing)
            }
            Slider(value: $value, in: range)
                .tint(GemTheme.accentCyan)
        }
    }
}
