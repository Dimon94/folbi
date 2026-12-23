import AppKit
import SwiftUI

struct SurfaceTheme: Equatable {
    struct MarkdownTokens: Equatable {
        let background: Color
        let text: Color
        let secondaryText: Color
        let heading: Color
        let link: Color
        let inlineCodeFill: Color
        let codeBlockFill: Color
        let blockquoteBorder: Color
        let tableBorder: Color
        let tablePrimaryRow: Color
        let tableAlternateRow: Color
        let thematicBreak: Color
    }

    struct InlineControlTokens: Equatable {
        let cornerRadius: CGFloat
        let primaryForeground: Color
        let primaryBackground: Color
        let secondaryForeground: Color
        let secondaryBackground: Color
        let border: Color
        let copiedForeground: Color
    }

    struct DiscoveryTokens: Equatable {
        let rowHoverFill: Color
        let selectedRowFill: Color
        let selectedRowBorder: Color
        let selectedRowPrimaryText: Color
        let selectedRowSecondaryText: Color
        let matchedText: Color
        let selectedMatchedText: Color
        let snippetHighlightFill: Color
        let snippetHighlightText: Color
        let selectedSnippetHighlightFill: Color
        let selectedSnippetHighlightText: Color
        let activeToggleFill: Color
        let activeToggleBorder: Color
        let activeToggleForeground: Color
        let inactiveToggleFill: Color
        let inactiveToggleBorder: Color
        let inactiveToggleForeground: Color
        let errorBannerFill: Color
        let errorBannerBorder: Color
        let errorBannerText: Color
    }

    let isBrandSkin: Bool
    let reduceTransparency: Bool
    let isHighContrast: Bool
    let usesLiquidGlass: Bool
    let usesTranslucentSidebar: Bool
    let windowBackground: Color
    let primarySurface: Color
    let layeredSurface: Color
    let headerSurface: Color
    let sidebarSurface: Color
    let tabStripSurface: Color
    let activeTabSurface: Color
    let floatingSurface: Color
    let primaryText: Color
    let secondaryText: Color
    let divider: Color
    let chromeBorder: Color
    let selection: Color
    let accent: Color
    let inlineControl: InlineControlTokens
    let discovery: DiscoveryTokens
    let markdown: MarkdownTokens

    var sidebarOutlineBackgroundColor: NSColor {
        if isBrandSkin {
            return NSColor(layeredSurface)
        }
        return usesTranslucentSidebar ? .clear : .controlBackgroundColor
    }

    static func resolve(
        appearanceMode: AppearanceMode,
        selectedTheme: EditorThemeName,
        colorScheme: ColorScheme,
        reduceTransparency: Bool = false,
        colorSchemeContrast: ColorSchemeContrast = .standard
    ) -> SurfaceTheme {
        let isHighContrast = colorSchemeContrast == .increased
        if appearanceMode.usesBrandSkin {
            let border = isHighContrast ? BrandPalette.secondaryText : BrandPalette.divider
            return SurfaceTheme(
                isBrandSkin: true,
                reduceTransparency: reduceTransparency,
                isHighContrast: isHighContrast,
                usesLiquidGlass: false,
                usesTranslucentSidebar: false,
                windowBackground: BrandPalette.window,
                primarySurface: BrandPalette.surface,
                layeredSurface: BrandPalette.layeredSurface,
                headerSurface: BrandPalette.layeredSurface,
                sidebarSurface: BrandPalette.layeredSurface,
                tabStripSurface: BrandPalette.layeredSurface,
                activeTabSurface: BrandPalette.surface,
                floatingSurface: BrandPalette.surface,
                primaryText: BrandPalette.primaryText,
                secondaryText: BrandPalette.secondaryText,
                divider: border,
                chromeBorder: border,
                selection: BrandPalette.selection,
                accent: BrandPalette.primaryAction,
                inlineControl: InlineControlTokens(
                    cornerRadius: 5,
                    primaryForeground: BrandPalette.primaryAction,
                    primaryBackground: BrandPalette.primaryAction.opacity(0.14),
                    secondaryForeground: BrandPalette.primaryText,
                    secondaryBackground: BrandPalette.surface,
                    border: border,
                    copiedForeground: BrandPalette.folderGreen
                ),
                discovery: DiscoveryTokens(
                    rowHoverFill: BrandPalette.divider.opacity(isHighContrast ? 0.55 : 0.35),
                    selectedRowFill: BrandPalette.selection,
                    selectedRowBorder: isHighContrast ? BrandPalette.primaryText : BrandPalette.primaryAction.opacity(0.6),
                    selectedRowPrimaryText: BrandPalette.primaryText,
                    selectedRowSecondaryText: isHighContrast ? BrandPalette.primaryText : BrandPalette.secondaryText,
                    matchedText: BrandPalette.primaryAction,
                    selectedMatchedText: BrandPalette.primaryText,
                    snippetHighlightFill: BrandPalette.primaryAction.opacity(isHighContrast ? 0.28 : 0.18),
                    snippetHighlightText: BrandPalette.primaryText,
                    selectedSnippetHighlightFill: BrandPalette.primaryAction,
                    selectedSnippetHighlightText: BrandPalette.surface,
                    activeToggleFill: BrandPalette.primaryAction.opacity(isHighContrast ? 0.24 : 0.15),
                    activeToggleBorder: isHighContrast ? BrandPalette.primaryAction : BrandPalette.primaryAction.opacity(0.55),
                    activeToggleForeground: BrandPalette.primaryAction,
                    inactiveToggleFill: BrandPalette.surface,
                    inactiveToggleBorder: border,
                    inactiveToggleForeground: isHighContrast ? BrandPalette.primaryText : BrandPalette.secondaryText,
                    errorBannerFill: Color(nsColor: .systemRed).opacity(isHighContrast ? 0.18 : 0.12),
                    errorBannerBorder: Color(nsColor: .systemRed).opacity(isHighContrast ? 0.85 : 0.45),
                    errorBannerText: BrandPalette.primaryText
                ),
                markdown: MarkdownTokens(
                    background: BrandPalette.surface,
                    text: BrandPalette.primaryText,
                    secondaryText: BrandPalette.secondaryText,
                    heading: BrandPalette.primaryText,
                    link: BrandPalette.primaryAction,
                    inlineCodeFill: BrandPalette.layeredSurface,
                    codeBlockFill: BrandPalette.layeredSurface,
                    blockquoteBorder: BrandPalette.divider,
                    tableBorder: BrandPalette.divider,
                    tablePrimaryRow: BrandPalette.surface,
                    tableAlternateRow: BrandPalette.layeredSurface,
                    thematicBreak: BrandPalette.divider
                )
            )
        }

        let effectiveColorScheme = appearanceMode.colorScheme ?? colorScheme
        let usesGlass = !reduceTransparency
        let sidebarSurface: Color = reduceTransparency ? Color(nsColor: .controlBackgroundColor) : .clear
        let tabStripSurface: Color = reduceTransparency ? Color(nsColor: .windowBackgroundColor) : .clear
        let activeTabSurface = Color(nsColor: .controlBackgroundColor)
        let floatingSurface: Color = (reduceTransparency || isHighContrast)
            ? Color(nsColor: .controlBackgroundColor)
            : Color(nsColor: .windowBackgroundColor)
        let divider: Color = isHighContrast
            ? Color(nsColor: .secondaryLabelColor)
            : Color(nsColor: .separatorColor)
        let chromeBorder: Color = isHighContrast
            ? Color(nsColor: .secondaryLabelColor)
            : (reduceTransparency ? Color(nsColor: .gridColor) : Color(nsColor: .separatorColor))
        return SurfaceTheme(
            isBrandSkin: false,
            reduceTransparency: reduceTransparency,
            isHighContrast: isHighContrast,
            usesLiquidGlass: usesGlass,
            usesTranslucentSidebar: usesGlass,
            windowBackground: Color(nsColor: .windowBackgroundColor),
            primarySurface: Color(nsColor: .windowBackgroundColor),
            layeredSurface: Color(nsColor: .controlBackgroundColor),
            headerSurface: Color(nsColor: .controlBackgroundColor),
            sidebarSurface: sidebarSurface,
            tabStripSurface: tabStripSurface,
            activeTabSurface: activeTabSurface,
            floatingSurface: floatingSurface,
            primaryText: .primary,
            secondaryText: .secondary,
            divider: divider,
            chromeBorder: chromeBorder,
            selection: Color(nsColor: .selectedContentBackgroundColor),
            accent: .accentColor,
            inlineControl: InlineControlTokens(
                cornerRadius: 5,
                primaryForeground: .accentColor,
                primaryBackground: Color.accentColor.opacity(0.14),
                secondaryForeground: .primary,
                secondaryBackground: Color(nsColor: .controlBackgroundColor),
                border: divider,
                copiedForeground: Color(nsColor: .systemGreen)
            ),
            discovery: DiscoveryTokens(
                rowHoverFill: Color.primary.opacity(isHighContrast ? 0.14 : (reduceTransparency ? 0.09 : 0.08)),
                selectedRowFill: Color(nsColor: .selectedContentBackgroundColor),
                selectedRowBorder: isHighContrast ? Color(nsColor: .alternateSelectedControlTextColor) : Color.clear,
                selectedRowPrimaryText: Color(nsColor: .alternateSelectedControlTextColor),
                selectedRowSecondaryText: isHighContrast
                    ? Color(nsColor: .alternateSelectedControlTextColor)
                    : Color(nsColor: .alternateSelectedControlTextColor).opacity(0.82),
                matchedText: isHighContrast ? .primary : .accentColor,
                selectedMatchedText: Color(nsColor: .alternateSelectedControlTextColor),
                snippetHighlightFill: Color.accentColor.opacity(isHighContrast ? 0.34 : (reduceTransparency ? 0.24 : 0.22)),
                snippetHighlightText: .primary,
                selectedSnippetHighlightFill: Color(nsColor: .alternateSelectedControlTextColor).opacity(isHighContrast ? 0.28 : 0.22),
                selectedSnippetHighlightText: Color(nsColor: .alternateSelectedControlTextColor),
                activeToggleFill: isHighContrast
                    ? Color(nsColor: .selectedContentBackgroundColor)
                    : Color.accentColor.opacity(reduceTransparency ? 0.22 : 0.18),
                activeToggleBorder: isHighContrast
                    ? Color(nsColor: .alternateSelectedControlTextColor)
                    : Color.accentColor.opacity(0.55),
                activeToggleForeground: isHighContrast
                    ? Color(nsColor: .alternateSelectedControlTextColor)
                    : .accentColor,
                inactiveToggleFill: reduceTransparency
                    ? Color(nsColor: .controlBackgroundColor)
                    : Color.primary.opacity(0.05),
                inactiveToggleBorder: chromeBorder,
                inactiveToggleForeground: isHighContrast ? .primary : .secondary,
                errorBannerFill: Color(nsColor: .systemRed).opacity(isHighContrast ? 0.24 : 0.14),
                errorBannerBorder: Color(nsColor: .systemRed).opacity(isHighContrast ? 0.85 : 0.45),
                errorBannerText: .primary
            ),
            markdown: resolveMarkdown(selectedTheme: selectedTheme, colorScheme: effectiveColorScheme)
        )
    }

    private static func resolveMarkdown(
        selectedTheme: EditorThemeName,
        colorScheme: ColorScheme
    ) -> MarkdownTokens {
        let isDark = colorScheme == .dark
        switch (selectedTheme, isDark) {
        case (.default, false):
            let background = color(0xFFFFFF)
            let layered = color(0xF3F4F6)
            let border = color(0xD8DEE4)
            return MarkdownTokens(
                background: background,
                text: color(0x24292F),
                secondaryText: color(0x6E7781),
                heading: color(0x1F2328),
                link: color(0x005CC5),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        case (.default, true):
            let background = color(0x1E1E1E)
            let layered = color(0x292929)
            let border = color(0x3C3C3C)
            return MarkdownTokens(
                background: background,
                text: color(0xD4D4D4),
                secondaryText: color(0x9D9D9D),
                heading: color(0xF0F0F0),
                link: color(0x4DA6FF),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        case (.github, false):
            let background = color(0xFFFFFF)
            let layered = color(0xF6F8FA)
            let border = color(0xD0D7DE)
            return MarkdownTokens(
                background: background,
                text: color(0x1F2328),
                secondaryText: color(0x6E7781),
                heading: color(0x1F2328),
                link: color(0x0550AE),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        case (.github, true):
            let background = color(0x0D1117)
            let layered = color(0x161B22)
            let border = color(0x30363D)
            return MarkdownTokens(
                background: background,
                text: color(0xE6EDF3),
                secondaryText: color(0x8B949E),
                heading: color(0xF0F6FC),
                link: color(0x79C0FF),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        case (.solarized, false):
            let background = color(0xFDF6E3)
            let layered = color(0xEEE8D5)
            let border = color(0xE2DBC8)
            return MarkdownTokens(
                background: background,
                text: color(0x586E75),
                secondaryText: color(0x657B83),
                heading: color(0x073642),
                link: color(0x268BD2),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        case (.solarized, true):
            let background = color(0x002B36)
            let layered = color(0x073642)
            let border = color(0x174A55)
            return MarkdownTokens(
                background: background,
                text: color(0x93A1A1),
                secondaryText: color(0x839496),
                heading: color(0xEEE8D5),
                link: color(0x268BD2),
                inlineCodeFill: layered,
                codeBlockFill: layered,
                blockquoteBorder: border,
                tableBorder: border,
                tablePrimaryRow: background,
                tableAlternateRow: layered,
                thematicBreak: border
            )
        }
    }

    private static func color(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

private struct SurfaceThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue = SurfaceTheme.resolve(
        appearanceMode: .system,
        selectedTheme: .default,
        colorScheme: .light
    )
}

extension EnvironmentValues {
    var surfaceTheme: SurfaceTheme {
        get { self[SurfaceThemeEnvironmentKey.self] }
        set { self[SurfaceThemeEnvironmentKey.self] = newValue }
    }
}
