import AppKit
import SwiftUI
import XCTest
@testable import Folbi

final class SurfaceThemeTests: XCTestCase {
    func testFolbiCreamResolvesBrandTokensRegardlessOfEditorThemeOrColorScheme() {
        let baseline = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light
        )

        XCTAssertTrue(baseline.isBrandSkin)
        XCTAssertEqual(baseline.windowBackground, BrandPalette.window)
        XCTAssertEqual(baseline.primarySurface, BrandPalette.surface)
        XCTAssertEqual(baseline.layeredSurface, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.headerSurface, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.primaryText, BrandPalette.primaryText)
        XCTAssertEqual(baseline.secondaryText, BrandPalette.secondaryText)
        XCTAssertEqual(baseline.divider, BrandPalette.divider)
        XCTAssertEqual(baseline.selection, BrandPalette.selection)
        XCTAssertEqual(baseline.accent, BrandPalette.primaryAction)
        XCTAssertEqual(baseline.markdown.background, BrandPalette.surface)
        XCTAssertEqual(baseline.markdown.text, BrandPalette.primaryText)
        XCTAssertEqual(baseline.markdown.secondaryText, BrandPalette.secondaryText)
        XCTAssertEqual(baseline.markdown.heading, BrandPalette.primaryText)
        XCTAssertEqual(baseline.markdown.link, BrandPalette.primaryAction)
        XCTAssertEqual(baseline.markdown.inlineCodeFill, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.markdown.codeBlockFill, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.markdown.blockquoteBorder, BrandPalette.divider)
        XCTAssertEqual(baseline.markdown.tableBorder, BrandPalette.divider)
        XCTAssertEqual(baseline.markdown.tablePrimaryRow, BrandPalette.surface)
        XCTAssertEqual(baseline.markdown.tableAlternateRow, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.markdown.thematicBreak, BrandPalette.divider)

        for editorTheme in EditorThemeName.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let resolved = SurfaceTheme.resolve(
                    appearanceMode: .folbiCream,
                    selectedTheme: editorTheme,
                    colorScheme: scheme
                )
                XCTAssertEqual(resolved, baseline)
            }
        }
    }

    func testNativeModesResolveEffectiveColorSchemeAndSystemChrome() {
        for editorTheme in EditorThemeName.allCases {
            let light = SurfaceTheme.resolve(
                appearanceMode: .light,
                selectedTheme: editorTheme,
                colorScheme: .light
            )
            let lightIgnoringDark = SurfaceTheme.resolve(
                appearanceMode: .light,
                selectedTheme: editorTheme,
                colorScheme: .dark
            )
            let systemLight = SurfaceTheme.resolve(
                appearanceMode: .system,
                selectedTheme: editorTheme,
                colorScheme: .light
            )

            XCTAssertFalse(light.isBrandSkin)
            XCTAssertEqual(light.windowBackground, Color(nsColor: .windowBackgroundColor))
            XCTAssertEqual(light.primarySurface, Color(nsColor: .windowBackgroundColor))
            XCTAssertEqual(light.layeredSurface, Color(nsColor: .controlBackgroundColor))
            XCTAssertEqual(light.headerSurface, Color(nsColor: .controlBackgroundColor))
            XCTAssertEqual(light.primaryText, .primary)
            XCTAssertEqual(light.secondaryText, .secondary)
            XCTAssertEqual(light.divider, Color(nsColor: .separatorColor))
            XCTAssertEqual(light.selection, Color(nsColor: .selectedContentBackgroundColor))
            XCTAssertEqual(light.accent, .accentColor)
            XCTAssertEqual(light, lightIgnoringDark)
            XCTAssertEqual(light, systemLight)

            let dark = SurfaceTheme.resolve(
                appearanceMode: .dark,
                selectedTheme: editorTheme,
                colorScheme: .dark
            )
            let darkIgnoringLight = SurfaceTheme.resolve(
                appearanceMode: .dark,
                selectedTheme: editorTheme,
                colorScheme: .light
            )
            let systemDark = SurfaceTheme.resolve(
                appearanceMode: .system,
                selectedTheme: editorTheme,
                colorScheme: .dark
            )

            XCTAssertFalse(dark.isBrandSkin)
            XCTAssertEqual(dark, darkIgnoringLight)
            XCTAssertEqual(dark, systemDark)
            XCTAssertNotEqual(light, dark)
        }
    }

    func testMarkdownBackgroundMatchesEditorThemesAcrossAllThemesAndSchemes() throws {
        for editorTheme in EditorThemeName.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let resolved = SurfaceTheme.resolve(
                    appearanceMode: .system,
                    selectedTheme: editorTheme,
                    colorScheme: scheme
                )
                let expectedNSColor = try XCTUnwrap(
                    EditorThemes.theme(editorTheme, colorScheme: scheme).background.usingColorSpace(.sRGB)
                )
                let actualNSColor = try XCTUnwrap(
                    NSColor(resolved.markdown.background).usingColorSpace(.sRGB)
                )

                XCTAssertEqual(actualNSColor.redComponent, expectedNSColor.redComponent, accuracy: 0.005)
                XCTAssertEqual(actualNSColor.greenComponent, expectedNSColor.greenComponent, accuracy: 0.005)
                XCTAssertEqual(actualNSColor.blueComponent, expectedNSColor.blueComponent, accuracy: 0.005)
                XCTAssertEqual(resolved.markdown.tablePrimaryRow, resolved.markdown.background)
                XCTAssertEqual(resolved.markdown.tableAlternateRow, resolved.markdown.codeBlockFill)
                XCTAssertEqual(resolved.markdown.inlineCodeFill, resolved.markdown.codeBlockFill)
                XCTAssertNotEqual(resolved.markdown.background, resolved.markdown.codeBlockFill)
            }
        }
    }

    func testSolarizedAndDefaultDarkUseDistinctNonGitHubMarkdownTokens() {
        let githubLight = SurfaceTheme.resolve(
            appearanceMode: .light,
            selectedTheme: .github,
            colorScheme: .light
        )
        let solarizedLight = SurfaceTheme.resolve(
            appearanceMode: .light,
            selectedTheme: .solarized,
            colorScheme: .light
        )
        let githubDark = SurfaceTheme.resolve(
            appearanceMode: .dark,
            selectedTheme: .github,
            colorScheme: .dark
        )
        let defaultDark = SurfaceTheme.resolve(
            appearanceMode: .dark,
            selectedTheme: .default,
            colorScheme: .dark
        )
        let solarizedDark = SurfaceTheme.resolve(
            appearanceMode: .dark,
            selectedTheme: .solarized,
            colorScheme: .dark
        )

        XCTAssertNotEqual(solarizedLight.markdown, githubLight.markdown)
        XCTAssertNotEqual(defaultDark.markdown, githubDark.markdown)
        XCTAssertNotEqual(solarizedDark.markdown, githubDark.markdown)
        XCTAssertNotEqual(solarizedDark.markdown, defaultDark.markdown)
    }
}
