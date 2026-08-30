import SwiftUI

/// COORD: repo://Folbi/AppearanceMode.swift
/// INPUT: `FolbiApp` 注入的外观值；repo://docs/adr/0004-folbi-cream-brand-skin.md
/// OUTPUT: 四种外观模式、稳定 rawValue、浅色方案和品牌皮肤判定
/// POS: 只派生外观语义；持久 owner 是 `FolbiApp` 的 `@AppStorage("appearanceMode")`
/// TEST: repo://FolbiTests/AppearanceModeTests.swift
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    case folbiCream

    var id: String { rawValue }

    /// 传给 `View.preferredColorScheme` 的值；跟随系统返回 nil。
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light, .folbiCream: return .light
        case .dark: return .dark
        }
    }

    /// 品牌皮肤只由第四种外观模式启用，不建立独立持久状态。
    var usesBrandSkin: Bool { self == .folbiCream }

    /// “显示”菜单中的展示名。
    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        case .folbiCream: return "Folbi 奶油色"
        }
    }
}

private struct AppearanceModeEnvironmentKey: EnvironmentKey {
    static let defaultValue = AppearanceMode.system
}

extension EnvironmentValues {
    /// `@AppStorage("appearanceMode")` 的只读视图投影；不持有第二份外观状态。
    var appearanceMode: AppearanceMode {
        get { self[AppearanceModeEnvironmentKey.self] }
        set { self[AppearanceModeEnvironmentKey.self] = newValue }
    }
}
