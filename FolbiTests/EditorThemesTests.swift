import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class EditorThemesTests: XCTestCase {
    func testCreamUsesFixedThemeAndLeavingRestoresPersistedSelection() {
        let suiteName = "EditorThemesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = WorkspaceModel(userDefaults: defaults)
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

        let relaunchedModel = WorkspaceModel(userDefaults: defaults)
        XCTAssertEqual(relaunchedModel.selectedTheme, .solarized)
        let restoredTheme = EditorThemes.effectiveTheme(
            selected: relaunchedModel.selectedTheme,
            appearanceMode: .dark,
            colorScheme: .dark
        )
        XCTAssertEqual(restoredTheme, EditorThemes.theme(.solarized, colorScheme: .dark))
        XCTAssertNotEqual(restoredTheme, creamTheme)
    }
}
