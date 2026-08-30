import AppKit
import SwiftUI
import XCTest
@testable import Folbi

final class AppearanceModeTests: XCTestCase {
    func testColorSchemeMappingCoversAllModes() {
        XCTAssertNil(AppearanceMode.system.colorScheme)
        XCTAssertEqual(AppearanceMode.light.colorScheme, .light)
        XCTAssertEqual(AppearanceMode.dark.colorScheme, .dark)
        XCTAssertEqual(AppearanceMode.folbiCream.colorScheme, .light)
    }

    func testPersistedRawValuesRemainStable() {
        XCTAssertEqual(AppearanceMode.system.rawValue, "system")
        XCTAssertEqual(AppearanceMode.light.rawValue, "light")
        XCTAssertEqual(AppearanceMode.dark.rawValue, "dark")
        XCTAssertEqual(AppearanceMode.folbiCream.rawValue, "folbiCream")
    }

    func testMenuDisplayNamesCoverAllModes() {
        XCTAssertEqual(AppearanceMode.system.displayName, "跟随系统")
        XCTAssertEqual(AppearanceMode.light.displayName, "浅色")
        XCTAssertEqual(AppearanceMode.dark.displayName, "深色")
        XCTAssertEqual(AppearanceMode.folbiCream.displayName, "Folbi 奶油色")
    }

    func testOnlyFolbiCreamEnablesBrandSkin() {
        XCTAssertFalse(AppearanceMode.system.usesBrandSkin)
        XCTAssertFalse(AppearanceMode.light.usesBrandSkin)
        XCTAssertFalse(AppearanceMode.dark.usesBrandSkin)
        XCTAssertTrue(AppearanceMode.folbiCream.usesBrandSkin)
    }

    func testWindowSurfaceUsesCreamAndRestoresSystemBackground() {
        let window = NSWindow()

        WindowSurfaceBridge.update(window: window, for: .folbiCream)
        XCTAssertEqual(window.backgroundColor, NSColor(BrandPalette.window))
        XCTAssertTrue(window.titlebarAppearsTransparent)

        for mode in [AppearanceMode.system, .light, .dark] {
            WindowSurfaceBridge.update(window: window, for: mode)
            XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
            XCTAssertFalse(window.titlebarAppearsTransparent)
        }
    }
}
