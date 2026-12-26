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
        XCTAssertEqual(baseline.sidebarSurface, BrandPalette.layeredSurface)
        XCTAssertEqual(baseline.sidebarOutlineBackgroundColor, NSColor(BrandPalette.layeredSurface))
        XCTAssertEqual(baseline.primaryText, BrandPalette.primaryText)
        XCTAssertEqual(baseline.secondaryText, BrandPalette.secondaryText)
        XCTAssertEqual(baseline.divider, BrandPalette.divider)
        XCTAssertEqual(baseline.selection, BrandPalette.selection)
        XCTAssertEqual(baseline.accent, BrandPalette.primaryAction)
        XCTAssertEqual(baseline.inlineControl.cornerRadius, 5)
        XCTAssertEqual(baseline.inlineControl.primaryForeground, BrandPalette.primaryAction)
        XCTAssertEqual(baseline.inlineControl.primaryBackground, BrandPalette.primaryAction.opacity(0.14))
        XCTAssertEqual(baseline.inlineControl.secondaryForeground, BrandPalette.primaryText)
        XCTAssertEqual(baseline.inlineControl.secondaryBackground, BrandPalette.surface)
        XCTAssertEqual(baseline.inlineControl.border, BrandPalette.divider)
        XCTAssertEqual(baseline.inlineControl.copiedForeground, BrandPalette.folderGreen)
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
            XCTAssertEqual(light.sidebarSurface, .clear)
            XCTAssertEqual(light.sidebarOutlineBackgroundColor, .clear)
            XCTAssertEqual(light.primaryText, .primary)
            XCTAssertEqual(light.secondaryText, .secondary)
            XCTAssertEqual(light.divider, Color(nsColor: .separatorColor))
            XCTAssertEqual(light.selection, Color(nsColor: .selectedContentBackgroundColor))
            XCTAssertEqual(light.accent, .accentColor)
            XCTAssertEqual(light.inlineControl.cornerRadius, 5)
            XCTAssertEqual(light.inlineControl.primaryForeground, .accentColor)
            XCTAssertEqual(light.inlineControl.primaryBackground, Color.accentColor.opacity(0.14))
            XCTAssertEqual(light.inlineControl.secondaryForeground, .primary)
            XCTAssertEqual(light.inlineControl.secondaryBackground, Color(nsColor: .controlBackgroundColor))
            XCTAssertEqual(light.inlineControl.border, Color(nsColor: .separatorColor))
            XCTAssertEqual(light.inlineControl.copiedForeground, Color(nsColor: .systemGreen))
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

    func testSidebarAndInlineControlTokensAcrossAllAppearanceModes() {
        for mode in AppearanceMode.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let theme = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme
                )
                XCTAssertEqual(theme.inlineControl.cornerRadius, 5)
                XCTAssertEqual(theme.inlineControl.border, theme.divider)
                XCTAssertEqual(theme.inlineControl.primaryForeground, theme.accent)
                XCTAssertEqual(theme.inlineControl.secondaryForeground, theme.primaryText)
                XCTAssertEqual(theme.headerSurface, theme.layeredSurface)
                if mode.usesBrandSkin {
                    XCTAssertEqual(theme.sidebarSurface, theme.layeredSurface)
                    XCTAssertEqual(theme.sidebarOutlineBackgroundColor, NSColor(theme.layeredSurface))
                    XCTAssertEqual(theme.inlineControl.secondaryBackground, theme.primarySurface)
                    XCTAssertEqual(theme.inlineControl.copiedForeground, BrandPalette.folderGreen)
                } else {
                    XCTAssertEqual(theme.sidebarSurface, .clear)
                    XCTAssertEqual(theme.sidebarOutlineBackgroundColor, .clear)
                    XCTAssertEqual(theme.inlineControl.secondaryBackground, theme.layeredSurface)
                    XCTAssertEqual(theme.inlineControl.copiedForeground, Color(nsColor: .systemGreen))
                }
            }
        }
    }

    func testNativeModesEnableGlassAndClearSidebarByDefaultAndSolidifyOnReduceTransparency() {
        for mode in [AppearanceMode.system, .light, .dark] {
            for scheme in [ColorScheme.light, .dark] {
                let standard = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: false,
                    colorSchemeContrast: .standard
                )
                let reduced = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: true,
                    colorSchemeContrast: .standard
                )

                XCTAssertFalse(standard.reduceTransparency)
                XCTAssertFalse(standard.isHighContrast)
                XCTAssertTrue(standard.usesLiquidGlass)
                XCTAssertTrue(standard.usesTranslucentSidebar)
                XCTAssertEqual(standard.sidebarSurface, .clear)
                XCTAssertEqual(FolderTreeView.backgroundColor(for: standard), .clear)

                XCTAssertTrue(reduced.reduceTransparency)
                XCTAssertFalse(reduced.isHighContrast)
                XCTAssertFalse(reduced.usesLiquidGlass)
                XCTAssertFalse(reduced.usesTranslucentSidebar)
                XCTAssertEqual(reduced.sidebarSurface, Color(nsColor: .controlBackgroundColor))
                XCTAssertEqual(FolderTreeView.backgroundColor(for: reduced), .controlBackgroundColor)
                XCTAssertNotEqual(reduced.sidebarSurface, standard.sidebarSurface)
                XCTAssertNotEqual(reduced.floatingSurface, standard.floatingSurface)
                XCTAssertNotEqual(reduced.chromeBorder, standard.chromeBorder)
            }
        }
    }

    func testIncreaseContrastProducesDistinctBordersAcrossAllAppearanceModes() {
        for mode in AppearanceMode.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let standard = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: false,
                    colorSchemeContrast: .standard
                )
                let increased = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: false,
                    colorSchemeContrast: .increased
                )

                XCTAssertFalse(standard.isHighContrast)
                XCTAssertTrue(increased.isHighContrast)
                XCTAssertNotEqual(increased.divider, standard.divider)
                XCTAssertNotEqual(increased.chromeBorder, standard.chromeBorder)

                if mode.usesBrandSkin {
                    XCTAssertFalse(increased.usesLiquidGlass)
                    XCTAssertFalse(increased.usesTranslucentSidebar)
                    XCTAssertEqual(increased.windowBackground, BrandPalette.window)
                    XCTAssertEqual(increased.primarySurface, BrandPalette.surface)
                    XCTAssertEqual(increased.layeredSurface, BrandPalette.layeredSurface)
                    XCTAssertEqual(increased.sidebarSurface, BrandPalette.layeredSurface)
                    XCTAssertEqual(increased.floatingSurface, BrandPalette.surface)
                    XCTAssertEqual(increased.divider, BrandPalette.secondaryText)
                    XCTAssertEqual(increased.chromeBorder, BrandPalette.secondaryText)
                    XCTAssertEqual(FolderTreeView.backgroundColor(for: increased), NSColor(BrandPalette.layeredSurface))
                } else {
                    XCTAssertNotEqual(increased.floatingSurface, standard.floatingSurface)
                    XCTAssertEqual(increased.divider, Color(nsColor: .secondaryLabelColor))
                    XCTAssertEqual(increased.chromeBorder, Color(nsColor: .secondaryLabelColor))
                }
            }
        }
    }

    func testFolbiCreamRemainsOpaqueWhenReduceTransparencyToggles() {
        let standard = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light,
            reduceTransparency: false,
            colorSchemeContrast: .standard
        )
        let reduced = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light,
            reduceTransparency: true,
            colorSchemeContrast: .standard
        )

        XCTAssertFalse(standard.usesLiquidGlass)
        XCTAssertFalse(standard.usesTranslucentSidebar)
        XCTAssertFalse(reduced.usesLiquidGlass)
        XCTAssertFalse(reduced.usesTranslucentSidebar)
        XCTAssertEqual(standard.sidebarSurface, BrandPalette.layeredSurface)
        XCTAssertEqual(reduced.sidebarSurface, BrandPalette.layeredSurface)
        XCTAssertEqual(standard.floatingSurface, BrandPalette.surface)
        XCTAssertEqual(reduced.floatingSurface, BrandPalette.surface)
        XCTAssertEqual(FolderTreeView.backgroundColor(for: standard), NSColor(BrandPalette.layeredSurface))
        XCTAssertEqual(FolderTreeView.backgroundColor(for: reduced), NSColor(BrandPalette.layeredSurface))
    }

    func testTabStripAndActiveTabSurfacesDifferAcrossAllModesAndAccessibilitySettings() {
        for mode in AppearanceMode.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for reduceTransparency in [false, true] {
                    for contrast in [ColorSchemeContrast.standard, .increased] {
                        let resolved = SurfaceTheme.resolve(
                            appearanceMode: mode,
                            selectedTheme: .default,
                            colorScheme: scheme,
                            reduceTransparency: reduceTransparency,
                            colorSchemeContrast: contrast
                        )

                        XCTAssertNotEqual(resolved.tabStripSurface, resolved.activeTabSurface)

                        if mode.usesBrandSkin {
                            XCTAssertEqual(resolved.tabStripSurface, BrandPalette.layeredSurface)
                            XCTAssertEqual(resolved.activeTabSurface, BrandPalette.surface)
                        } else {
                            XCTAssertEqual(resolved.activeTabSurface, Color(nsColor: .controlBackgroundColor))
                            if reduceTransparency {
                                XCTAssertEqual(resolved.tabStripSurface, Color(nsColor: .windowBackgroundColor))
                            } else {
                                XCTAssertEqual(resolved.tabStripSurface, .clear)
                            }
                        }
                    }
                }
            }
        }
    }

    func testDiscoveryTokensAdaptAcrossModesContrastAndReduceTransparency() {
        for mode in AppearanceMode.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let standard = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: false,
                    colorSchemeContrast: .standard
                )
                let reduced = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: true,
                    colorSchemeContrast: .standard
                )
                let highContrast = SurfaceTheme.resolve(
                    appearanceMode: mode,
                    selectedTheme: .default,
                    colorScheme: scheme,
                    reduceTransparency: false,
                    colorSchemeContrast: .increased
                )

                XCTAssertNotEqual(standard.discovery.selectedRowFill, standard.discovery.selectedMatchedText)
                XCTAssertNotEqual(standard.discovery.selectedRowFill, standard.discovery.selectedRowPrimaryText)
                XCTAssertNotEqual(standard.discovery.rowHoverFill, standard.discovery.selectedRowFill)
                XCTAssertNotEqual(highContrast.discovery, standard.discovery)

                if mode.usesBrandSkin {
                    XCTAssertEqual(standard.discovery.selectedRowFill, BrandPalette.selection)
                    XCTAssertEqual(standard.discovery.selectedMatchedText, BrandPalette.primaryText)
                    XCTAssertEqual(standard.discovery.matchedText, BrandPalette.primaryAction)
                    XCTAssertEqual(standard.discovery, reduced.discovery)
                } else {
                    XCTAssertEqual(standard.discovery.selectedRowFill, Color(nsColor: .selectedContentBackgroundColor))
                    XCTAssertEqual(standard.discovery.selectedRowPrimaryText, Color(nsColor: .alternateSelectedControlTextColor))
                    XCTAssertEqual(standard.discovery.selectedMatchedText, Color(nsColor: .alternateSelectedControlTextColor))
                    XCTAssertNotEqual(reduced.discovery.inactiveToggleFill, standard.discovery.inactiveToggleFill)
                    XCTAssertNotEqual(highContrast.discovery.activeToggleFill, standard.discovery.activeToggleFill)
                }
            }
        }
    }
}
