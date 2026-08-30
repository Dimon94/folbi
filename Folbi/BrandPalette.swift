import SwiftUI

/// COORD: repo://Folbi/BrandPalette.swift
/// INPUT: ticket #50 已确认色板；repo://docs/adr/0004-folbi-cream-brand-skin.md
/// OUTPUT: Folbi 奶油色品牌皮肤的 canonical 语义颜色
/// POS: 只拥有品牌颜色，不拥有外观选择、内容状态或语义状态颜色
/// TEST: app build；颜色值由已确认视觉基线做手工设计 QA
enum BrandPalette {
    static let window = color(0xEEDFCC)
    static let surface = color(0xFFF9EF)
    static let layeredSurface = color(0xF5EBDD)
    static let primaryText = color(0x3A3127)
    static let secondaryText = color(0x776A5C)
    static let divider = color(0xD8C9B7)
    static let selection = color(0xF4DCC0)
    static let primaryAction = color(0xB9503C)
    static let brandYellow = color(0xF7C842)
    static let folderGreen = color(0x278F50)

    private static func color(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
