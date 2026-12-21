import SwiftUI

public enum GemTheme {
    public static let canvasBackground = Color(red: 0.05, green: 0.06, blue: 0.08)
    public static let panelSurface = Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.92)
    public static let elevatedSurface = Color(red: 0.15, green: 0.17, blue: 0.21)
    public static let borderSubtle = Color.white.opacity(0.12)

    public static let accentCyan = Color(red: 0.16, green: 0.80, blue: 0.96)
    public static let accentAmber = Color(red: 0.98, green: 0.72, blue: 0.22)
    public static let recordCrimson = Color(red: 0.95, green: 0.22, blue: 0.26)
    public static let statusGreen = Color(red: 0.22, green: 0.85, blue: 0.48)

    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.68)
    public static let textMuted = Color.white.opacity(0.45)

    public static let cornerRadiusCard: CGFloat = 16
    public static let cornerRadiusPill: CGFloat = 10
}
