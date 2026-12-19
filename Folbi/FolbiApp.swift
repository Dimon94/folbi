import AppKit
import SwiftUI

@main
struct FolbiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = WorkspaceModel.shared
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

    static func update(window: NSWindow, for appearanceMode: AppearanceMode) {
        let usesBrandSkin = appearanceMode.usesBrandSkin
        window.backgroundColor = usesBrandSkin
            ? NSColor(BrandPalette.window)
            : .windowBackgroundColor
        window.titlebarAppearsTransparent = usesBrandSkin
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        handleTermination(for: WorkspaceModel.shared) { shouldTerminate in
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    }

    @MainActor
    func handleTermination(
        for model: WorkspaceModel,
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        guard model.hasUnresolvedDocumentChanges || model.hasActiveWrite else {
            return .terminateNow
        }
        Task { @MainActor in
            let shouldTerminate = await model.confirmCanAbandonCurrentDocument()
            reply(shouldTerminate)
        }
        return .terminateLater
    }

    @MainActor
    @objc func undo(_ sender: Any?) {
        performUndo(for: WorkspaceModel.shared)
    }

    @MainActor
    @objc func redo(_ sender: Any?) {
        performRedo(for: WorkspaceModel.shared)
    }

    @MainActor
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validateMenuItem(menuItem, for: WorkspaceModel.shared)
    }

    @MainActor
    func performUndo(for model: WorkspaceModel) {
        model.sidebarUndoManager.undo()
    }

    @MainActor
    func performRedo(for model: WorkspaceModel) {
        model.sidebarUndoManager.redo()
    }

    @MainActor
    func validateMenuItem(_ menuItem: NSMenuItem, for model: WorkspaceModel) -> Bool {
        if menuItem.action == #selector(undo(_:)) {
            menuItem.title = model.sidebarUndoManager.undoMenuItemTitle
            return model.sidebarUndoManager.canUndo
        }
        if menuItem.action == #selector(redo(_:)) {
            menuItem.title = model.sidebarUndoManager.redoMenuItemTitle
            return model.sidebarUndoManager.canRedo
        }
        return false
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
            Button(model.roots.isEmpty ? "打开文件夹…" : "替换根文件夹…") {
                model.chooseFolder()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("添加文件夹到侧边栏…") {
                model.chooseFolderToAdd()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

            // 「打开最近」子菜单：条目与置灰由工作区模型发布状态驱动，无第二真相源（spec #38 §5）。
            Menu("打开最近") {
                ForEach(model.recentFolders.menuItems) { folder in
                    Button(folder.displayName) {
                        Task {
                            await model.openRecentFolder(at: folder.path)
                        }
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
            .disabled(model.roots.isEmpty)

            Button("新建文件夹…") {
                model.createItem(isDirectory: true)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(model.roots.isEmpty)

            Divider()

            Button("重命名") {
                NotificationCenter.default.post(name: .renameSelectedSidebarItem, object: nil)
            }
            .disabled(!model.canModifySelectedTreeItem)

            Button("移到废纸篓") {
                Task {
                    await model.trashSelectedItem()
                }
            }
            .disabled(!model.canModifySelectedTreeItem)
        }

        CommandGroup(replacing: .saveItem) {
            Button("保存") {
                Task {
                    _ = await model.save()
                }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave)
        }

        CommandGroup(replacing: .printItem) {
            Button("快速打开…") {
                NotificationCenter.default.post(name: .openQuickOpen, object: nil)
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(model.roots.isEmpty)
        }

        CommandGroup(after: .textEditing) {
            Divider()

            Button("在文件夹中查找…") {
                NotificationCenter.default.post(name: .focusProjectSearch, object: nil)
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(model.roots.isEmpty)
        }
    }
}
