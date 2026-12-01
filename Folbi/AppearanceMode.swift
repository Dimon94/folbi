import SwiftUI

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
    var appearanceMode: AppearanceMode {
        get { self[AppearanceModeEnvironmentKey.self] }
        set { self[AppearanceModeEnvironmentKey.self] = newValue }
    }
}
