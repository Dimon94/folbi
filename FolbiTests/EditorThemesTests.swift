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
}
