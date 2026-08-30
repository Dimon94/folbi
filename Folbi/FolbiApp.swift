import AppKit
import SwiftUI

/// COORD: repo://Folbi/FolbiApp.swift
/// INPUT: 唯一外观选择、工作区模型、BrandPalette 和 SwiftUI Window scene
/// OUTPUT: 主窗口、菜单命令及奶油色窗口壳层的 AppKit 投影
/// POS: 持有外观偏好并配置窗口入口；不拥有工作区、编辑器主题或内容状态
/// TEST: repo://FolbiTests/AppearanceModeTests.swift；repo://docs/qa/2026-08-30-brand-upgrade-smoke.md
@main
struct FolbiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = WorkspaceModel.shared
    /// PARAM: `appearanceMode` 是跨启动稳定的 UserDefaults 键，默认跟随系统。
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system

    var body: some Scene {
        Window("Folbi", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 720, minHeight: 480)
                .preferredColorScheme(appearanceMode.colorScheme)
                .environment(\.appearanceMode, appearanceMode)
                .background(WindowSurfaceBridge(appearanceMode: appearanceMode))
        }
        .defaultSize(width: 1_100, height: 720)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            FolbiCommands(model: model, appearanceMode: $appearanceMode)
        }
    }
}

/// 把唯一外观模式投影到 SwiftUI 尚未覆盖的 AppKit 窗口壳层。
struct WindowSurfaceBridge: NSViewRepresentable {
    let appearanceMode: AppearanceMode

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            Self.update(window: window, for: appearanceMode)
        }
    }

    /// OUT: 奶油色让标题栏透出品牌窗口表面；其他外观恢复动态系统背景与原生标题栏。
    /// INVARIANT: 只投影 `appearanceMode`，不持有第二份外观状态。
    /// TEST: repo://FolbiTests/AppearanceModeTests.swift
    static func update(window: NSWindow, for appearanceMode: AppearanceMode) {
        let usesBrandSkin = appearanceMode.usesBrandSkin
        window.backgroundColor = usesBrandSkin
            ? NSColor(BrandPalette.window)
            : .windowBackgroundColor
        window.titlebarAppearsTransparent = usesBrandSkin
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        WorkspaceModel.shared.confirmCanAbandonCurrentDocument() ? .terminateNow : .terminateCancel
    }
}

private struct FolbiCommands: Commands {
    @ObservedObject var model: WorkspaceModel
    @Binding var appearanceMode: AppearanceMode

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            // 快捷键 ⌘⇧V 单一绑定在菜单项上；非 Markdown 文档（含无文档）时菜单项隐藏。
            if MarkdownPreviewability.isPreviewable(documentURL: model.documentURL) {
                Button("切换预览") {
                    NotificationCenter.default.post(name: .toggleMarkdownPreview, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Divider()
            }

            Picker("外观", selection: $appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("打开文件夹…") {
                model.chooseFolder()
            }
            .keyboardShortcut("o", modifiers: .command)

            // 「打开最近」子菜单：条目与置灰由工作区模型发布状态驱动，无第二真相源（spec #38 §5）。
            Menu("打开最近") {
                ForEach(model.recentFolders.menuItems) { folder in
                    Button(folder.displayName) {
                        model.openRecentFolder(at: folder.path)
                    }
                    .help(folder.path)
                }
                if !model.recentFolders.isEmpty {
                    Divider()
                }
                Button("清除最近") {
                    model.clearRecentFolders()
                }
                .disabled(model.recentFolders.isEmpty)
            }

            Divider()

            Button("新建文件…") {
                model.createItem(isDirectory: false)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model.rootNode == nil)

            Button("新建文件夹…") {
                model.createItem(isDirectory: true)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(model.rootNode == nil)
        }

        CommandGroup(replacing: .saveItem) {
            Button("保存") {
                _ = model.save()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(model.documentURL == nil || !model.isDirty)
        }
    }
}
