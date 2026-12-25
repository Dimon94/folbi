import SwiftUI

enum BrandPalette {
    static let window = color(0xEEDFCC)
    static let surface = color(0xFFF9EF)
    static let layeredSurface = color(0xF5EBDD)
    static let primaryText = color(0x3A3127)
    static let secondaryText = color(0x776A5C)
    static let divider = color(0xD8C9B7)
    static let selection = color(0xF4DCC0)
    static let primaryAction = color(0xB9503C)
    static let folderGreen = color(0x278F50)
    static let warningForeground = color(0x8F3A00)
    static let warningForegroundHighContrast = color(0x5E2300)
    static let warningBackground = color(0x8F3A00).opacity(0.10)
    static let warningBorder = color(0x8F3A00).opacity(0.32)

    private static func color(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
