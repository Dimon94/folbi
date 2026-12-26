import AppKit
import SwiftUI

@main
struct FolbiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system
    @AppStorage(WorkspaceSessionPreferences.restoreSessionAtLaunchKey)
    private var restoreSessionAtLaunch = WorkspaceSessionPreferences.defaultRestoreSessionAtLaunch

    var body: some Scene {
        WindowGroup("Folbi", id: "workspace") {
            WorkspaceWindowView(appearanceMode: appearanceMode)
        }
        .defaultSize(width: 1_100, height: 720)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            FolbiCommands(
                appearanceMode: $appearanceMode,
                restoreSessionAtLaunch: $restoreSessionAtLaunch
            )
        }
    }
}

private struct WorkspaceWindowView: View {
    let appearanceMode: AppearanceMode
    @StateObject private var model: WorkspaceModel = {
        let shouldRestoreRoots = WorkspaceWindowRegistry.shared.claimLaunchRestoration()
        let workspace = WorkspaceModel(restoresPersistedRootsAtLaunch: shouldRestoreRoots)
        WorkspaceWindowRegistry.shared.register(workspace)
        return workspace
    }()

    var body: some View {
        ContentView(model: model)
            .frame(minWidth: 720, minHeight: 480)
            .preferredColorScheme(appearanceMode.colorScheme)
            .environment(\.appearanceMode, appearanceMode)
            .focusedSceneValue(\.workspaceModel, model)
            .background(
                WindowSurfaceBridge(
                    appearanceMode: appearanceMode,
                    model: model
                )
            )
    }
}

struct WindowSurfaceBridge: NSViewRepresentable {
    let appearanceMode: AppearanceMode
    let model: WorkspaceModel?

    init(appearanceMode: AppearanceMode, model: WorkspaceModel? = nil) {
        self.appearanceMode = appearanceMode
        self.model = model
    }

    func makeCoordinator() -> WindowLifecycleCoordinator {
        WindowLifecycleCoordinator()
    }

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            Self.update(window: window, for: appearanceMode)
            if let model {
                context.coordinator.attach(window: window, model: model)
            }
        }
    }

    static func update(window: NSWindow, for appearanceMode: AppearanceMode) {
        let usesBrandSkin = appearanceMode.usesBrandSkin
        window.backgroundColor = usesBrandSkin
            ? NSColor(BrandPalette.window)
            : .windowBackgroundColor
        window.titlebarAppearsTransparent = usesBrandSkin
    }

    @MainActor
    final class WindowLifecycleCoordinator: NSObject, NSWindowDelegate {
        private weak var attachedWindow: NSWindow?
        private weak var originalDelegate: NSWindowDelegate?
        private weak var model: WorkspaceModel?
        private var isConfirmingClose = false
        private var allowClose = false

        func attach(window: NSWindow, model: WorkspaceModel) {
            self.model = model
            WorkspaceWindowRegistry.shared.attach(window: window, to: model)
            guard attachedWindow !== window else { return }
            attachedWindow = window
            if window.delegate !== self {
                originalDelegate = window.delegate
                window.delegate = self
            }
        }

        override func responds(to aSelector: Selector!) -> Bool {
            if super.responds(to: aSelector) {
                return true
            }
            return originalDelegate?.responds(to: aSelector) ?? false
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if super.responds(to: aSelector) {
                return self
            }
            return originalDelegate
        }

        func windowDidBecomeKey(_ notification: Notification) {
            originalDelegate?.windowDidBecomeKey?(notification)
            if let model, let window = notification.object as? NSWindow ?? attachedWindow {
                WorkspaceWindowRegistry.shared.markActive(model, window: window)
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if allowClose {
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
            guard let model else {
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
            guard model.hasUnresolvedDocumentChanges || model.hasActiveWrite else {
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
            if !isConfirmingClose {
                isConfirmingClose = true
                Task { @MainActor [weak self, weak model, weak sender] in
                    guard let self, let model, let sender else { return }
                    let canClose = await model.confirmCanAbandonAllDocuments()
                    self.isConfirmingClose = false
                    if canClose {
                        self.allowClose = true
                        sender.close()
                    }
                }
            }
            return false
        }

        func windowWillClose(_ notification: Notification) {
            originalDelegate?.windowWillClose?(notification)
            if let model {
                model.cleanupForWindowClose()
                WorkspaceWindowRegistry.shared.unregister(model)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let registry: WorkspaceWindowRegistry

    override init() {
        self.registry = .shared
        super.init()
    }

    init(registry: WorkspaceWindowRegistry) {
        self.registry = registry
        super.init()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        handleTermination(for: registry.openWorkspaces) { shouldTerminate in
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    }

    func handleTermination(
        for model: WorkspaceModel,
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        handleTermination(for: [model], reply: reply)
    }

    func handleTermination(
        for models: [WorkspaceModel],
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        let pendingModels = models.filter { $0.hasUnresolvedDocumentChanges || $0.hasActiveWrite }
        guard !pendingModels.isEmpty else {
            for model in models {
                model.flushWorkspaceSession()
            }
            return .terminateNow
        }
        Task { @MainActor in
            for model in pendingModels {
                let canAbandon = await model.confirmCanAbandonAllDocuments()
                if !canAbandon {
                    reply(false)
                    return
                }
            }
            for model in models {
                model.flushWorkspaceSession()
            }
            reply(true)
        }
        return .terminateLater
    }

    @objc func undo(_ sender: Any?) {
        guard let model = registry.activeWorkspace else { return }
        performUndo(for: model)
    }

    @objc func redo(_ sender: Any?) {
        guard let model = registry.activeWorkspace else { return }
        performRedo(for: model)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let model = registry.activeWorkspace else { return false }
        return validateMenuItem(menuItem, for: model)
    }

    func performUndo(for model: WorkspaceModel) {
        model.sidebarUndoManager.undo()
    }

    func performRedo(for model: WorkspaceModel) {
        model.sidebarUndoManager.redo()
    }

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
    @FocusedValue(\.workspaceModel) private var focusedModel
    @FocusedValue(\.splitPaneCommand) private var splitPaneCommand
    @ObservedObject private var registry = WorkspaceWindowRegistry.shared
    @Environment(\.openWindow) private var openWindow
    @Binding var appearanceMode: AppearanceMode
    @Binding var restoreSessionAtLaunch: Bool

    private var activeModel: WorkspaceModel? {
        focusedModel ?? registry.activeWorkspace
    }

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Toggle("启动时恢复标签页和分栏", isOn: $restoreSessionAtLaunch)
        }

        CommandGroup(after: .sidebar) {
            Button(splitPaneCommand?.title ?? "切换分栏") {
                splitPaneCommand?.toggle()
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(splitPaneCommand?.isEnabled != true)

            if let model = activeModel {
                ActiveViewCommands(model: model)
            }

            Picker("外观", selection: $appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("新建窗口") {
                openWindow(id: "workspace")
            }
            .keyboardShortcut("n", modifiers: [.command, .option])

            Divider()

            if let model = activeModel {
                ActiveFileCommands(model: model)
            }
        }

        CommandGroup(replacing: .saveItem) {
            if let model = activeModel {
                ActiveSaveAndCloseCommands(model: model)
            }
        }

        CommandGroup(replacing: .printItem) {
            if let model = activeModel {
                ActiveQuickOpenCommands(model: model)
            }
        }

        CommandGroup(after: .textEditing) {
            if let model = activeModel {
                ActiveProjectSearchCommands(model: model)
            }
        }
    }
}

private struct ActiveViewCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Group {
            if MarkdownPreviewability.isPreviewable(documentURL: model.documentURL) {
                Button("切换预览") {
                    NotificationCenter.default.post(
                        name: .toggleMarkdownPreview,
                        object: model.windowID
                    )
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Divider()
            }

            Button("切换分栏方向") {
                model.toggleSplitOrientation()
            }
            .keyboardShortcut("\\", modifiers: [.command, .option])
            .disabled(model.tabs.isEmpty)

            Divider()

            Button("上一个标签页") {
                model.selectPreviousTab()
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(model.tabs.count < 2)

            Button("下一个标签页") {
                model.selectNextTab()
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(model.tabs.count < 2)

            Divider()
        }
    }
}

private struct ActiveFileCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Group {
            Button(model.roots.isEmpty ? "打开文件夹…" : "替换根文件夹…") {
                model.chooseFolder()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("添加文件夹到侧边栏…") {
                model.chooseFolderToAdd()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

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
                NotificationCenter.default.post(
                    name: .renameSelectedSidebarItem,
                    object: model.windowID
                )
            }
            .disabled(!model.canModifySelectedTreeItem)

            Button("移到废纸篓") {
                Task {
                    await model.trashSelectedItem()
                }
            }
            .disabled(!model.canModifySelectedTreeItem)
        }
    }
}

private struct ActiveSaveAndCloseCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Group {
            Button("保存") {
                Task {
                    _ = await model.save()
                }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave)

            Button(model.tabs.isEmpty ? "关闭窗口" : "关闭标签页") {
                if model.tabs.isEmpty {
                    (WorkspaceWindowRegistry.shared.window(for: model) ?? NSApp?.keyWindow)?.performClose(nil)
                } else {
                    Task {
                        _ = await model.closeActiveTab()
                    }
                }
            }
            .keyboardShortcut("w", modifiers: .command)
        }
    }
}

private struct ActiveQuickOpenCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Button("快速打开…") {
            NotificationCenter.default.post(
                name: .openQuickOpen,
                object: model.windowID
            )
        }
        .keyboardShortcut("p", modifiers: .command)
        .disabled(model.roots.isEmpty)
    }
}

private struct ActiveProjectSearchCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Group {
            Divider()

            Button("在文件夹中查找…") {
                NotificationCenter.default.post(
                    name: .focusProjectSearch,
                    object: model.windowID
                )
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(model.roots.isEmpty)
        }
    }
}
