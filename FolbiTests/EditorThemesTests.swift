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
}
