import AppKit
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class EditorThemesTests: XCTestCase {
    func testCreamUsesFixedThemeAndRelaunchRestoresDefaultTheme() {
        let model = WorkspaceModel()
        model.selectedTheme = .solarized

        let creamTheme = EditorThemes.effectiveTheme(
            selected: model.selectedTheme,
            appearanceMode: .folbiCream,
            colorScheme: .dark
        )
        XCTAssertEqual(creamTheme, EditorThemes.effectiveTheme(
            selected: .default,
            appearanceMode: .folbiCream,
            colorScheme: .light
        ))

        let restoredTheme = EditorThemes.effectiveTheme(
            selected: model.selectedTheme,
            appearanceMode: .dark,
            colorScheme: .dark
        )
        XCTAssertEqual(restoredTheme, EditorThemes.theme(.solarized, colorScheme: .dark))
        XCTAssertNotEqual(restoredTheme, creamTheme)

        let relaunchedModel = WorkspaceModel()
        XCTAssertEqual(relaunchedModel.selectedTheme, .default)
    }

    func testThemesReuseCachedColorInstancesAcrossCalls() {
        for name in EditorThemeName.allCases {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let first = EditorThemes.theme(name, colorScheme: scheme)
                let second = EditorThemes.theme(name, colorScheme: scheme)
                XCTAssertTrue(first.background === second.background)
                XCTAssertTrue(first.text.color === second.text.color)
            }
        }

        let firstFolbi = EditorThemes.effectiveTheme(
            selected: .default,
            appearanceMode: .folbiCream,
            colorScheme: .light
        )
        let secondFolbi = EditorThemes.effectiveTheme(
            selected: .solarized,
            appearanceMode: .folbiCream,
            colorScheme: .dark
        )
        XCTAssertTrue(firstFolbi.background === secondFolbi.background)
        XCTAssertTrue(firstFolbi.text.color === secondFolbi.text.color)
    }

    func testFolbiCreamThemeMapsBrandColorsPairingsAndFontFlags() {
        let syntaxOrange = srgbColor(0xA95300)

        assertThemeAttributes(
            selected: .default,
            appearanceMode: .folbiCream,
            colorScheme: .light,
            background: NSColor(BrandPalette.surface),
            text: NSColor(BrandPalette.primaryText),
            keyword: NSColor(BrandPalette.primaryAction),
            type: srgbColor(0x1F7A42),
            value: syntaxOrange,
            number: syntaxOrange,
            string: syntaxOrange,
            comment: NSColor(BrandPalette.secondaryText),
            line: NSColor(BrandPalette.layeredSurface),
            selection: NSColor(BrandPalette.selection)
        )
    }

    func testStandardThemesMapColorsPairingsAndFontFlags() {
        let cases: [(
            name: EditorThemeName,
            colorScheme: ColorScheme,
            background: Int,
            text: Int,
            keyword: Int,
            type: Int,
            value: Int,
            number: Int,
            string: Int,
            comment: Int,
            line: Int,
            selection: Int
        )] = [
            (.default, .light, 0xFFFFFF, 0x24292F, 0x9A1B4A, 0x005CC5, 0x032F62, 0x005CC5, 0x0A3069, 0x6E7781, 0xF3F4F6, 0xB6D7FF),
            (.default, .dark, 0x1E1E1E, 0xD4D4D4, 0xC586C0, 0x4EC9B0, 0x9CDCFE, 0xB5CEA8, 0xCE9178, 0x6A9955, 0x292929, 0x264F78),
            (.github, .light, 0xFFFFFF, 0x1F2328, 0xCF222E, 0x8250DF, 0x0550AE, 0x0550AE, 0x0A3069, 0x6E7781, 0xF6F8FA, 0xB6D7FF),
            (.github, .dark, 0x0D1117, 0xE6EDF3, 0xFF7B72, 0xD2A8FF, 0x79C0FF, 0x79C0FF, 0xA5D6FF, 0x8B949E, 0x161B22, 0x264F78),
            (.solarized, .light, 0xFDF6E3, 0x657B83, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0x93A1A1, 0xEEE8D5, 0xD7E4E8),
            (.solarized, .dark, 0x002B36, 0x839496, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0x586E75, 0x073642, 0x174A55)
        ]

        for entry in cases {
            assertThemeAttributes(
                selected: entry.name,
                appearanceMode: nil,
                colorScheme: entry.colorScheme,
                background: srgbColor(entry.background),
                text: srgbColor(entry.text),
                keyword: srgbColor(entry.keyword),
                type: srgbColor(entry.type),
                value: srgbColor(entry.value),
                number: srgbColor(entry.number),
                string: srgbColor(entry.string),
                comment: srgbColor(entry.comment),
                line: srgbColor(entry.line),
                selection: srgbColor(entry.selection)
            )
        }
    }

    private func assertThemeAttributes(
        selected name: EditorThemeName,
        appearanceMode: AppearanceMode?,
        colorScheme: ColorScheme,
        background: NSColor,
        text: NSColor,
        keyword: NSColor,
        type: NSColor,
        value: NSColor,
        number: NSColor,
        string: NSColor,
        comment: NSColor,
        line: NSColor,
        selection: NSColor,
        file: StaticString = #filePath,
        lineNumber: UInt = #line
    ) {
        let theme = appearanceMode.map {
            EditorThemes.effectiveTheme(
                selected: name,
                appearanceMode: $0,
                colorScheme: colorScheme
            )
        } ?? EditorThemes.theme(name, colorScheme: colorScheme)

        XCTAssertEqual(theme.text.color, text, file: file, line: lineNumber)
        XCTAssertEqual(theme.insertionPoint, text, file: file, line: lineNumber)
        XCTAssertEqual(theme.invisibles.color, comment, file: file, line: lineNumber)
        XCTAssertEqual(theme.background, background, file: file, line: lineNumber)
        XCTAssertEqual(theme.lineHighlight, line, file: file, line: lineNumber)
        XCTAssertEqual(theme.selection, selection, file: file, line: lineNumber)
        XCTAssertEqual(theme.keywords.color, keyword, file: file, line: lineNumber)
        XCTAssertEqual(theme.commands.color, keyword, file: file, line: lineNumber)
        XCTAssertEqual(theme.types.color, type, file: file, line: lineNumber)
        XCTAssertEqual(theme.attributes.color, type, file: file, line: lineNumber)
        XCTAssertEqual(theme.variables.color, text, file: file, line: lineNumber)
        XCTAssertEqual(theme.values.color, value, file: file, line: lineNumber)
        XCTAssertEqual(theme.numbers.color, number, file: file, line: lineNumber)
        XCTAssertEqual(theme.strings.color, string, file: file, line: lineNumber)
        XCTAssertEqual(theme.characters.color, string, file: file, line: lineNumber)
        XCTAssertEqual(theme.comments.color, comment, file: file, line: lineNumber)

        XCTAssertTrue(theme.keywords.bold, file: file, line: lineNumber)
        XCTAssertFalse(theme.keywords.italic, file: file, line: lineNumber)
        XCTAssertFalse(theme.comments.bold, file: file, line: lineNumber)
        XCTAssertTrue(theme.comments.italic, file: file, line: lineNumber)

        for plainAttribute in [
            theme.text,
            theme.invisibles,
            theme.commands,
            theme.types,
            theme.attributes,
            theme.variables,
            theme.values,
            theme.numbers,
            theme.strings,
            theme.characters
        ] {
            XCTAssertFalse(plainAttribute.bold, file: file, line: lineNumber)
            XCTAssertFalse(plainAttribute.italic, file: file, line: lineNumber)
        }
    }

    private func srgbColor(_ hex: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
