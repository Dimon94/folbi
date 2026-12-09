import AppKit
import MarkdownUI
import SwiftUI
import XCTest
@testable import Folbi

final class MarkdownPreviewThemeTests: XCTestCase {
    func testBrandSkinUsesFolbiPaletteForEveryThemeAndColorScheme() {
        for themeName in EditorThemeName.allCases {
            for colorScheme in [ColorScheme.light, .dark] {
                let editorTheme = EditorThemes.theme(themeName, colorScheme: colorScheme)
                let palette = MarkdownPreviewPalette.resolve(
                    editorTheme: editorTheme,
                    brandSkinEnabled: true
                )

                XCTAssertEqual(palette, .folbi, "\(themeName.rawValue)-\(colorScheme)")
                XCTAssertEqual(palette.surface, BrandPalette.surface)
                XCTAssertEqual(palette.layeredSurface, BrandPalette.layeredSurface)
                XCTAssertEqual(palette.primaryText, BrandPalette.primaryText)
                XCTAssertEqual(palette.secondaryText, BrandPalette.secondaryText)
                XCTAssertEqual(palette.divider, BrandPalette.divider)
                XCTAssertEqual(palette.link, BrandPalette.primaryAction)
            }
        }
    }

    func testNonBrandModesDerivePaletteFromEveryEditorThemeAndColorScheme() {
        for themeName in EditorThemeName.allCases {
            for colorScheme in [ColorScheme.light, .dark] {
                let editorTheme = EditorThemes.theme(themeName, colorScheme: colorScheme)
                let palette = MarkdownPreviewPalette.resolve(
                    editorTheme: editorTheme,
                    brandSkinEnabled: false
                )
                let expectedPrimaryText = Color(nsColor: editorTheme.text.color)

                XCTAssertEqual(
                    palette.surface,
                    Color(nsColor: editorTheme.background),
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertEqual(
                    palette.layeredSurface,
                    Color(nsColor: editorTheme.lineHighlight),
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertEqual(
                    palette.primaryText,
                    expectedPrimaryText,
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertEqual(
                    palette.secondaryText,
                    expectedPrimaryText.opacity(0.72),
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertEqual(
                    palette.divider,
                    expectedPrimaryText.opacity(0.22),
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertEqual(
                    palette.link,
                    Color(nsColor: editorTheme.values.color),
                    "\(themeName.rawValue)-\(colorScheme)"
                )
                XCTAssertNotEqual(palette, .folbi, "\(themeName.rawValue)-\(colorScheme)")
                XCTAssertNotEqual(
                    palette.surface,
                    palette.layeredSurface,
                    "\(themeName.rawValue)-\(colorScheme)"
                )

                _ = MarkdownUI.Theme.markdownPreview(palette)
            }
        }
    }
}
