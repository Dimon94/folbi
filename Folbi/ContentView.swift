import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import Combine
import SwiftUI


struct EmptyStateEntrancePolicy {
    private var hasConsumedEntry = false

    mutating func consumeEntry(reduceMotion: Bool) -> Bool {
        guard !hasConsumedEntry else { return false }
        hasConsumedEntry = true
        return !reduceMotion
    }
}

struct BannerMotionPolicy: Equatable {
    let animatesTransition: Bool
    let slidesVertically: Bool

    static func resolve(reduceMotion: Bool) -> BannerMotionPolicy {
        BannerMotionPolicy(
            animatesTransition: !reduceMotion,
            slidesVertically: !reduceMotion
        )
    }

    var transition: AnyTransition {
        slidesVertically ? .move(edge: .bottom).combined(with: .opacity) : .identity
    }

    var animation: Animation? {
        animatesTransition ? .easeOut(duration: 0.2) : nil
    }
}

enum SidebarMode: Hashable, Identifiable {
    case files
    case search

    var id: Self { self }

    var title: String {
        switch self {
        case .files:
            return "文件"
        case .search:
            return "搜索"
        }
    }
}

struct SplitPaneCommand {
    let title: String
    let isEnabled: Bool
    let toggle: () -> Void
}

struct ContentView: View {
    @ObservedObject var model: WorkspaceModel
    private let historyToggle: AnyPublisher<Void, Never>
    private let focusWindow: @MainActor () -> NSWindow?

    init(
        model: WorkspaceModel,
        historyToggle: AnyPublisher<Void, Never> = Empty<Void, Never>().eraseToAnyPublisher(),
        focusWindow: @escaping @MainActor () -> NSWindow? = { NSApp?.keyWindow ?? NSApp?.mainWindow }
    ) {
        self.model = model
        self.historyToggle = historyToggle
        self.focusWindow = focusWindow
    }

    @State private var detailMode: DetailViewMode = .content
    @State private var sidebarMode: SidebarMode = .files
    @State private var isQuickOpenPresented = false
    @State private var projectSearchFocusTrigger = 0
    @StateObject private var projectSearchState = ProjectSearchState()
    @State private var editorStates: [UUID: SourceEditorState] = [:]
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPreviewing: Bool {
        model.isPreviewingMarkdown
    }

    private var splitPaneCommand: SplitPaneCommand {
        SplitPaneCommand(
            title: model.splitMode.isSplit ? "关闭分栏" : "切换分栏",
            isEnabled: model.canSplitPane
        ) {
            model.toggleSplitPane()
        }
    }

    private var isShowingHistory: Bool {
        detailMode.isShowingHistory
    }

    private var activeTabContent: WorkspaceContent? {
        model.activeTab?.content ?? model.currentContent
    }

    private var availableSegments: [DetailViewSegment] {
        DetailViewSegment.available(
            content: activeTabContent,
            hasGitHistory: model.gitHistory != nil
        )
    }

    private var detailSegmentBinding: Binding<DetailViewSegment> {
        Binding(
            get: {
                detailMode.activeSegment(
                    content: activeTabContent,
                    hasGitHistory: model.gitHistory != nil,
                    isPreviewingMarkdown: isPreviewing
                )
            },
            set: { segment in
                switch segment {
                case .content:
                    detailMode = .content
                    if model.splitMode.isMarkdownPreviewSplit {
                        model.closeSplitPane()
                    }
                case .markdownPreview:
                    guard model.canPreviewActiveTab else { return }
                    detailMode = .content
                    model.openMarkdownPreview()
                case .gitHistory:
                    detailMode.select(
                        segment: .gitHistory,
                        content: activeTabContent,
                        gitHistory: model.gitHistory,
                        resignFirstResponder: { resignEditorFocus() }
                    )
                }
            }
        )
    }

    static func splitControlHelpText(isSplit: Bool) -> String {
        isSplit ? "关闭分栏（⌘\\）" : "打开分栏（⌘\\）"
    }

    static func shouldShowPaneHeader(isSplit: Bool, content: WorkspaceContent) -> Bool {
        if isSplit {
            return true
        }
        switch content {
        case .document:
            return false
        case .image, .readOnlyPreview, .unsupportedFile:
            return true
        }
    }

    static func panePreviewBadgeTitle(for content: WorkspaceContent, isMarkdownPreviewPane: Bool = false) -> String? {
        if isMarkdownPreviewPane {
            return "预览"
        }
        if case .readOnlyPreview = content {
            return "预览"
        }
        return nil
    }

    private var modeSwitcherHelpText: String {
        availableSegments.contains(.markdownPreview) ? "切换视图模式（预览：⌘⇧V）" : "切换视图模式"
    }

    private var surfaceTheme: SurfaceTheme {
        SurfaceTheme.resolve(
            appearanceMode: appearanceMode,
            selectedTheme: model.selectedTheme,
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            colorSchemeContrast: colorSchemeContrast
        )
    }

    private var bannerMotionPolicy: BannerMotionPolicy {
        BannerMotionPolicy.resolve(reduceMotion: reduceMotion)
    }

    private func editorStateBinding(for tabID: UUID) -> Binding<SourceEditorState> {
        Binding(
            get: { editorStates[tabID] ?? SourceEditorState() },
            set: { editorStates[tabID] = $0 }
        )
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if model.roots.isEmpty {
                    EmptySidebar(model: model)
                } else {
                    VStack(spacing: 0) {
                        Picker("侧边栏模式", selection: $sidebarMode) {
                            Text(SidebarMode.files.title).tag(SidebarMode.files)
                            Text(SidebarMode.search.title).tag(SidebarMode.search)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .accessibilityLabel("侧边栏模式")

                        Divider()
                            .overlay(surfaceTheme.divider)

                        if sidebarMode == .files {
                            FolderTreeView(model: model) {
                                detailMode = .content
                            }
                                .accessibilityLabel("文件树")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            Divider()
                                .overlay(surfaceTheme.divider)

                            SidebarFooter(model: model)
                        } else {
                            ProjectSearchSidebarView(
                                model: model,
                                searchState: projectSearchState,
                                focusTrigger: projectSearchFocusTrigger,
                                onSelectMatch: { match in
                                    Task { @MainActor in
                                        let opened = await model.openFile(
                                            at: match.fileURL,
                                            targetLine: match.lineNumber,
                                            targetColumn: match.column,
                                            targetLength: match.matchUTF16Length
                                        )
                                        if opened {
                                            detailMode = .content
                                        }
                                    }
                                }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceTheme.sidebarSurface)
        } detail: {
            ZStack {
                VStack(spacing: 0) {
                    if !model.tabs.isEmpty {
                        EditorTabStripView(model: model, isPreviewing: isPreviewing) { tabID in
                            detailMode = .content
                            model.selectTab(id: tabID)
                        }
                    }

                    detailContentView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .opacity(isShowingHistory ? 0 : 1)
                .allowsHitTesting(!isShowingHistory)
                .accessibilityHidden(isShowingHistory)

                if let historyModel = detailMode.historyModel {
                    GitHistoryView(model: historyModel)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceTheme.isBrandSkin || surfaceTheme.reduceTransparency ? surfaceTheme.primarySurface : Color.clear)
            .overlay(alignment: .bottom) {
                if let trashRecord = model.pendingTrashUndo {
                    TrashUndoBanner(itemName: trashRecord.itemName) {
                        Task {
                            _ = await model.undoTrash(trashRecord)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, model.documentURL != nil ? 38 : 24)
                    .transition(bannerMotionPolicy.transition)
                }
            }
            .animation(bannerMotionPolicy.animation, value: model.pendingTrashUndo?.id)
        }
        .navigationSplitViewStyle(.balanced)
        .background(surfaceTheme.isBrandSkin || surfaceTheme.reduceTransparency ? surfaceTheme.windowBackground : Color.clear)
        .foregroundStyle(surfaceTheme.primaryText)
        .tint(surfaceTheme.isBrandSkin ? surfaceTheme.accent : nil)
        .environment(\.surfaceTheme, surfaceTheme)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    Button("添加文件夹到侧边栏…") {
                        model.chooseFolderToAdd()
                    }

                    Button(model.roots.isEmpty ? "打开文件夹…" : "打开并替换文件夹…") {
                        model.chooseFolder()
                    }

                    if !model.recentFolders.isEmpty {
                        Divider()

                        Section("最近文件夹") {
                            ForEach(model.recentFolders.menuItems) { folder in
                                Button(folder.displayName) {
                                    Task {
                                        await model.openRecentFolder(at: folder.path)
                                    }
                                }
                                .help(folder.path)
                            }
                        }
                    }
                } label: {
                    Label("文件夹", systemImage: "folder")
                }
                .help("打开、添加或切换最近文件夹")
            }

            if model.documentURL != nil && detailMode.showsDocumentToolbarItems {
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task {
                            _ = await model.save()
                        }
                    } label: {
                        Label("保存", systemImage: "square.and.arrow.down")
                    }
                    .disabled(!model.canSave)
                    .help("保存当前文件（⌘S）")
                }

                if !appearanceMode.usesBrandSkin {
                    ToolbarItem(placement: .automatic) {
                        Picker("主题", selection: $model.selectedTheme) {
                            ForEach(EditorThemeName.allCases) { theme in
                                Text(theme.rawValue).tag(theme)
                            }
                        }
                        .pickerStyle(.menu)
                        .help("编辑器主题")
                    }
                }
            }

            if !model.tabs.isEmpty && detailMode.showsDocumentToolbarItems {
                ToolbarItem(placement: .automatic) {
                    Menu {
                        ForEach(SplitOrientation.allCases) { orientation in
                            Button {
                                model.openSplitPane(orientation: orientation)
                            } label: {
                                if model.splitOrientation == orientation {
                                    Label(orientation.displayName, systemImage: "checkmark")
                                } else {
                                    Text(orientation.displayName)
                                }
                            }
                            .disabled(!splitPaneCommand.isEnabled && !model.splitMode.isSplit)
                        }

                        Divider()

                        Button(splitPaneCommand.title) {
                            splitPaneCommand.toggle()
                        }
                        .disabled(!splitPaneCommand.isEnabled)
                    } label: {
                        Label(
                            splitPaneCommand.title,
                            systemImage: model.splitOrientation.symbolName
                        )
                        .foregroundStyle(model.splitMode.isSplit ? surfaceTheme.accent : surfaceTheme.primaryText)
                    } primaryAction: {
                        splitPaneCommand.toggle()
                    }
                    .tint(model.splitMode.isSplit ? surfaceTheme.accent : nil)
                    .disabled(!splitPaneCommand.isEnabled)
                    .help(Self.splitControlHelpText(isSplit: model.splitMode.isSplit))
                }
            }

            if availableSegments.count > 1 {
                ToolbarItem(placement: .automatic) {
                    Picker("视图模式", selection: detailSegmentBinding) {
                        ForEach(availableSegments) { segment in
                            Text(segment.title(documentURL: model.activeTab?.documentURL ?? model.documentURL))
                                .tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("视图模式")
                    .help(modeSwitcherHelpText)
                }
            }
        }
        .focusedSceneValue(\.splitPaneCommand, splitPaneCommand)
        .onChange(of: model.activeTabID) { _ in
            detailMode = .content
        }
        .onChange(of: model.tabs.map(\.id)) { tabIDs in
            let activeSet = Set(tabIDs)
            editorStates = editorStates.filter { activeSet.contains($0.key) }
        }
        .onChange(of: model.gitHistory.map { ObjectIdentifier($0) }) { _ in
            if case .gitHistory(let currentHistory) = detailMode,
               model.gitHistory.map(ObjectIdentifier.init) != ObjectIdentifier(currentHistory) {
                detailMode = .content
            }
        }
        .onAppear {
            Task {
                await model.restoreRootFoldersAtLaunch()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleMarkdownPreview)) { notification in
            if let targetID = notification.object as? UUID {
                guard targetID == model.windowID else { return }
            } else if let window = focusWindow(), !window.isKeyWindow {
                return
            }
            guard model.canPreviewActiveTab || model.isPreviewingMarkdown else { return }
            if detailMode.isShowingHistory {
                detailMode = .content
                if !model.isPreviewingMarkdown {
                    model.openMarkdownPreview()
                }
            } else {
                model.toggleMarkdownPreview()
            }
        }
        .onReceive(historyToggle) { _ in
            toggleHistory()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openQuickOpen)) { notification in
            if let targetID = notification.object as? UUID {
                guard targetID == model.windowID else { return }
            } else if let window = focusWindow(), !window.isKeyWindow {
                return
            }
            guard !model.roots.isEmpty else { return }
            resignEditorFocus()
            isQuickOpenPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusProjectSearch)) { notification in
            if let targetID = notification.object as? UUID {
                guard targetID == model.windowID else { return }
            } else if let window = focusWindow(), !window.isKeyWindow {
                return
            }
            guard !model.roots.isEmpty else { return }
            isQuickOpenPresented = false
            sidebarMode = .search
            projectSearchFocusTrigger &+= 1
        }
        .onChange(of: model.roots.map(\.url)) { rootURLs in
            projectSearchState.clearResults()
            if rootURLs.isEmpty {
                isQuickOpenPresented = false
                sidebarMode = .files
            }
        }
        .onDisappear {
            projectSearchState.clearResults()
        }
        .overlay {
            if isQuickOpenPresented && !model.roots.isEmpty {
                QuickOpenOverlayView(
                    model: model,
                    hostWindow: focusWindow(),
                    onDismiss: {
                        isQuickOpenPresented = false
                    },
                    onFileOpened: {
                        detailMode = .content
                    }
                )
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isQuickOpenPresented)
    }

    @ViewBuilder
    private var detailContentView: some View {
        if let primaryTab = model.primaryTab {
            if case .markdownPreview(let orientation) = model.splitMode,
               let documentURL = primaryTab.documentURL {
                splitContainer(orientation: orientation) {
                    DetailPaneView(
                        model: model,
                        tab: primaryTab,
                        pane: .primary,
                        isEditable: !isShowingHistory,
                        isFocusedPane: true,
                        showsFocusIndicator: true,
                        showsPaneHeader: true,
                        editorState: editorStateBinding(for: primaryTab.id)
                    )
                    LiveMarkdownPreviewPane(
                        tab: primaryTab,
                        documentURL: documentURL,
                        rootURL: model.root(containing: documentURL)?.url,
                        onClose: {
                            model.closeSplitPane()
                        }
                    )
                }
            } else if case .splitTabs(_, let orientation) = model.splitMode,
                      let secondaryTab = model.secondaryTab {
                splitContainer(orientation: orientation) {
                    DetailPaneView(
                        model: model,
                        tab: primaryTab,
                        pane: .primary,
                        isEditable: !isShowingHistory,
                        isFocusedPane: model.focusedPane == .primary,
                        showsFocusIndicator: true,
                        showsPaneHeader: true,
                        editorState: editorStateBinding(for: primaryTab.id)
                    )
                    DetailPaneView(
                        model: model,
                        tab: secondaryTab,
                        pane: .secondary,
                        isEditable: !isShowingHistory,
                        isFocusedPane: model.focusedPane == .secondary,
                        showsFocusIndicator: true,
                        showsPaneHeader: true,
                        editorState: editorStateBinding(for: secondaryTab.id)
                    )
                }
            } else {
                DetailPaneView(
                    model: model,
                    tab: primaryTab,
                    pane: .primary,
                    isEditable: !isShowingHistory,
                    isFocusedPane: true,
                    showsFocusIndicator: false,
                    showsPaneHeader: Self.shouldShowPaneHeader(isSplit: false, content: primaryTab.content),
                    editorState: editorStateBinding(for: primaryTab.id)
                )
            }
        } else {
            EmptyEditor(model: model)
                .id(model.roots.isEmpty)
        }
    }

    @ViewBuilder
    private func splitContainer<Content: View>(
        orientation: SplitOrientation,
        @ViewBuilder content: () -> Content
    ) -> some View {
        switch orientation {
        case .horizontal:
            HSplitView {
                content()
            }
        case .vertical:
            VSplitView {
                content()
            }
        }
    }

    @MainActor
    static func resignEditorFocus(in window: NSWindow? = nil) {
        (window ?? NSApp?.keyWindow ?? NSApp?.mainWindow)?.makeFirstResponder(nil)
    }

    @MainActor
    private func resignEditorFocus() {
        Self.resignEditorFocus(in: focusWindow())
    }

    @MainActor
    private func toggleHistory() {
        if detailMode.isShowingHistory {
            detailMode = .content
        } else {
            detailMode.select(
                segment: .gitHistory,
                content: model.currentContent,
                gitHistory: model.gitHistory,
                resignFirstResponder: { resignEditorFocus() }
            )
        }
    }
}

private struct TrashUndoBanner: View {
    let itemName: String
    let onUndo: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        HStack(spacing: 18) {
            Text("已将“\(itemName)”移到废纸篓")
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(surfaceTheme.primaryText)
            Button("撤销", action: onUndo)
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .foregroundStyle(surfaceTheme.accent)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .folbiGlassSurface(in: Capsule(style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已将“\(itemName)”移到废纸篓")
    }
}

private struct EmptySidebar: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.title)
                .foregroundStyle(surfaceTheme.secondaryText)
                .accessibilityHidden(true)
            Button("打开文件夹…") {
                model.chooseFolder()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 420)
    }
}

struct UnsupportedFileView: View {
    let url: URL
    let reason: String
    let onOpenInDefaultApp: () -> Void
    let onRevealInFinder: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "doc")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(surfaceTheme.secondaryText)
                .accessibilityHidden(true)
                .padding(.bottom, 14)

            Text(url.lastPathComponent)
                .font(.title3.weight(.medium))
                .foregroundStyle(surfaceTheme.primaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)

            Text(reason)
                .font(.body)
                .foregroundStyle(surfaceTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .padding(.bottom, 20)

            HStack(spacing: 10) {
                Button("用默认应用打开", action: onOpenInDefaultApp)
                    .buttonStyle(.borderedProminent)
                Button("在 Finder 中显示", action: onRevealInFinder)
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : Color.clear)
    }
}

private struct SidebarFooter: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        Button {
            model.chooseFolderToAdd()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(surfaceTheme.primaryText)
                Text("添加文件夹…")
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.primaryText)
                Spacer()
                Text("⌘⇧O")
                    .font(.caption2)
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(surfaceTheme.sidebarSurface)
        .help("添加文件夹到侧边栏（⌘⇧O）")
        .accessibilityLabel("添加文件夹到侧边栏")
    }
}

private struct EmptyEditor: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entrancePolicy = EmptyStateEntrancePolicy()
    @State private var isIllustrationVisible = false

    var body: some View {
        VStack(spacing: 14) {
            Image(model.roots.isEmpty
                  ? "OpenFolderEmptyStateIllustration"
                  : "ContentEmptyStateIllustration")
                .resizable()
                .scaledToFill()
                .frame(width: 220, height: 120)
                .clipped()
                .opacity(isIllustrationVisible ? 1 : 0)
                .offset(y: isIllustrationVisible ? 0 : 4)
                .accessibilityHidden(true)
            Text(model.roots.isEmpty ? "打开一个文件夹开始" : "从左侧选择一个文件")
                .font(.title3)
            if model.roots.isEmpty {
                Button("打开文件夹…") {
                    model.chooseFolder()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if entrancePolicy.consumeEntry(reduceMotion: reduceMotion) {
                withAnimation(.easeOut(duration: 0.18)) {
                    isIllustrationVisible = true
                }
            } else {
                isIllustrationVisible = true
            }
        }
    }
}

private struct DetailPaneHeaderView: View {
    let title: String
    let symbolName: String
    let pathHelpText: String
    let isFocusedPane: Bool
    let showsFocusIndicator: Bool
    let showsDirtyIndicator: Bool
    let showsIssueIndicator: Bool
    let previewBadgeTitle: String?
    let closeHelpText: String
    let closeAccessibilityLabel: String
    let onClose: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isCloseHovering = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if showsIssueIndicator {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("存在冲突或保存错误")
                } else if showsDirtyIndicator {
                    Circle()
                        .fill(surfaceTheme.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("未保存")
                }

                Image(systemName: symbolName)
                    .font(.system(size: 11))
                    .foregroundStyle(isFocusedPane ? surfaceTheme.primaryText : surfaceTheme.secondaryText)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 12, weight: isFocusedPane ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isFocusedPane ? surfaceTheme.primaryText : surfaceTheme.secondaryText)

                if let previewBadgeTitle {
                    Text(previewBadgeTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(surfaceTheme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(surfaceTheme.accent.opacity(0.12))
                        )
                }

                Spacer(minLength: 4)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isCloseHovering ? surfaceTheme.primaryText : surfaceTheme.secondaryText)
                        .frame(width: 18, height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isCloseHovering ? surfaceTheme.primaryText.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isCloseHovering = hovering
                }
                .help(closeHelpText)
                .accessibilityLabel(closeAccessibilityLabel)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
            .background(surfaceTheme.headerSurface)
            .overlay(alignment: .top) {
                if showsFocusIndicator {
                    Rectangle()
                        .fill(isFocusedPane ? surfaceTheme.accent : Color.clear)
                        .frame(height: 2)
                }
            }
            .help(pathHelpText)

            Divider()
                .overlay(surfaceTheme.divider)
        }
    }
}

private struct DetailPaneView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var tab: WorkspaceTab
    let pane: WorkspacePane
    let isEditable: Bool
    let isFocusedPane: Bool
    let showsFocusIndicator: Bool
    let showsPaneHeader: Bool
    let editorState: Binding<SourceEditorState>
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 0) {
            if showsPaneHeader {
                DetailPaneHeaderView(
                    title: tab.displayName,
                    symbolName: FileTreeIcon.symbolName(for: tab.url, isDirectory: false),
                    pathHelpText: tab.url.path,
                    isFocusedPane: isFocusedPane,
                    showsFocusIndicator: showsFocusIndicator,
                    showsDirtyIndicator: tab.isDirty,
                    showsIssueIndicator: tab.externalDocumentState.hasIssue || tab.automaticSaveError != nil,
                    previewBadgeTitle: ContentView.panePreviewBadgeTitle(for: tab.content),
                    closeHelpText: "关闭 \(tab.displayName)",
                    closeAccessibilityLabel: "关闭 \(tab.displayName)",
                    onClose: {
                        Task {
                            _ = await model.closeTab(id: tab.id)
                        }
                    }
                )
            } else if showsFocusIndicator {
                Rectangle()
                    .fill(isFocusedPane ? surfaceTheme.accent : surfaceTheme.divider)
                    .frame(height: 2)
            }

            Group {
                switch tab.content {
                case .document(let documentURL):
                    VStack(spacing: 0) {
                        EditorPane(
                            model: model,
                            tab: tab,
                            pane: pane,
                            documentURL: documentURL,
                            isEditable: isEditable,
                            editorState: editorState
                        )
                        .id("\(tab.id.uuidString)-\(tab.documentRevision)")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider()
                            .overlay(surfaceTheme.divider)

                        DocumentStatusBar(model: model, tab: tab, documentURL: documentURL)
                    }
                case .image(let url):
                    ImagePanel(url: url)
                        .id(url)
                case .readOnlyPreview(let url, let format):
                    FilePreviewView(
                        url: url,
                        format: format,
                        revision: tab.previewRevision,
                        onReload: { model.reloadPreview(for: tab) }
                    )
                    .id(url)
                case .unsupportedFile(let url, let reason):
                    UnsupportedFileView(
                        url: url,
                        reason: reason,
                        onOpenInDefaultApp: {
                            model.openInDefaultApp(url)
                        },
                        onRevealInFinder: {
                            model.revealInFinder(url)
                        }
                    )
                    .id(url)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            TapGesture().onEnded {
                model.focusPane(pane)
            }
        )
    }
}

private struct LiveMarkdownPreviewPane: View {
    @ObservedObject var tab: WorkspaceTab
    let documentURL: URL
    let rootURL: URL?
    let onClose: () -> Void
    @StateObject private var controller: LiveMarkdownPreviewController

    init(tab: WorkspaceTab, documentURL: URL, rootURL: URL?, onClose: @escaping () -> Void) {
        self.tab = tab
        self.documentURL = documentURL
        self.rootURL = rootURL
        self.onClose = onClose
        _controller = StateObject(
            wrappedValue: LiveMarkdownPreviewController(initialText: tab.text)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            DetailPaneHeaderView(
                title: tab.displayName,
                symbolName: FileTreeIcon.symbolName(for: documentURL, isDirectory: false),
                pathHelpText: documentURL.path,
                isFocusedPane: false,
                showsFocusIndicator: true,
                showsDirtyIndicator: false,
                showsIssueIndicator: false,
                previewBadgeTitle: ContentView.panePreviewBadgeTitle(for: tab.content, isMarkdownPreviewPane: true),
                closeHelpText: "关闭预览（⌘\\）",
                closeAccessibilityLabel: "关闭预览",
                onClose: onClose
            )

            MarkdownPreviewView(
                text: controller.renderedText,
                documentURL: documentURL,
                rootURL: rootURL
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            controller.bind(tab: tab, documentURL: documentURL)
        }
        .onChange(of: tab.id) { _ in
            controller.bind(tab: tab, documentURL: documentURL)
        }
        .onChange(of: documentURL) { newDocumentURL in
            controller.bind(tab: tab, documentURL: newDocumentURL)
        }
        .onDisappear {
            controller.cancel()
        }
    }
}

/// 文档状态栏：路径 + 未保存/外部冲突提示。编辑与预览两种模式下都保持可见。
private struct DocumentStatusBar: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var tab: WorkspaceTab
    let documentURL: URL
    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isShowingSaveErrorPopover = false
    @State private var isShowingUnreadablePopover = false

    var body: some View {
        HStack(spacing: 8) {
            Text(documentURL.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(documentURL.path)
            Spacer(minLength: 8)
            if tab.documentEditorKind == .plainText {
                Text("纯文本（长行）")
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
            switch tab.externalDocumentState {
            case .modifiedOnDisk:
                HStack(spacing: 6) {
                    Label("磁盘内容已变化", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    InlineActionButton(title: "覆盖磁盘", style: .primary) {
                        Task {
                            _ = await model.overwriteDiskFromBuffer(tab: tab)
                        }
                    }
                    InlineActionButton(title: "重新载入", style: .secondary) {
                        Task {
                            _ = await model.reloadFromDisk(tab: tab)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            case .deletedOrMoved:
                HStack(spacing: 6) {
                    Label(
                        tab.isDirty ? "文件已被外部删除或移动（有未保存修改）" : "文件已被外部删除或移动",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                    InlineActionButton(title: "重新创建文件", style: .primary) {
                        Task {
                            _ = await model.overwriteDiskFromBuffer(tab: tab)
                        }
                    }
                    InlineActionButton(title: "关闭文件", style: .secondary) {
                        Task {
                            _ = await model.closeTab(id: tab.id)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            case .unreadableOnDisk(let reason):
                HStack(spacing: 6) {
                    Button {
                        isShowingUnreadablePopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text("磁盘文件无法读取")
                            Image(systemName: "info.circle")
                        }
                        .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .help("查看磁盘文件无法读取的原因")
                    .popover(isPresented: $isShowingUnreadablePopover, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("磁盘文件无法读取")
                                .font(.headline)
                                .foregroundStyle(surfaceTheme.primaryText)
                            Text(reason)
                                .font(.callout)
                                .foregroundStyle(surfaceTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("点击“覆盖磁盘”写回当前内容，或点击“关闭文件”。")
                                .font(.caption)
                                .foregroundStyle(surfaceTheme.secondaryText)
                        }
                        .padding(12)
                        .frame(width: 280, alignment: .leading)
                        .background(surfaceTheme.primarySurface)
                    }
                    InlineActionButton(title: "覆盖磁盘", style: .primary) {
                        isShowingUnreadablePopover = false
                        Task {
                            _ = await model.overwriteDiskFromBuffer(tab: tab)
                        }
                    }
                    InlineActionButton(title: "关闭文件", style: .secondary) {
                        isShowingUnreadablePopover = false
                        Task {
                            _ = await model.closeTab(id: tab.id)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            case .synced:
                if let error = tab.automaticSaveError {
                    HStack(spacing: 6) {
                        Button {
                            isShowingSaveErrorPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text("自动保存失败")
                                Image(systemName: "info.circle")
                            }
                            .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .help("查看自动保存失败原因")
                        .popover(isPresented: $isShowingSaveErrorPopover, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("自动保存失败")
                                    .font(.headline)
                                    .foregroundStyle(surfaceTheme.primaryText)
                                Text(error)
                                    .font(.callout)
                                    .foregroundStyle(surfaceTheme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("点击“重试保存”或按 ⌘S 手动保存。")
                                    .font(.caption)
                                    .foregroundStyle(surfaceTheme.secondaryText)
                            }
                            .padding(12)
                            .frame(width: 280, alignment: .leading)
                            .background(surfaceTheme.primarySurface)
                        }
                        InlineActionButton(title: "重试保存", style: .primary) {
                            isShowingSaveErrorPopover = false
                            Task {
                                _ = await model.save(tab: tab)
                            }
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                } else if tab.isDirty {
                    Text("未保存")
                        .foregroundStyle(surfaceTheme.secondaryText)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26, alignment: .leading)
        .background(surfaceTheme.layeredSurface)
        .onChange(of: tab.automaticSaveError) { error in
            if error == nil {
                isShowingSaveErrorPopover = false
            }
        }
        .onChange(of: tab.externalDocumentState) { state in
            if case .unreadableOnDisk = state {
                return
            }
            isShowingUnreadablePopover = false
        }
    }
}

private struct EditorPane: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var tab: WorkspaceTab
    let pane: WorkspacePane
    let documentURL: URL
    let isEditable: Bool
    @Binding var editorState: SourceEditorState

    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme
    @State private var editorInput = EditorInput()
    @State private var languageCache = DetectedLanguageCache()

    var body: some View {
        Group {
            switch tab.documentEditorKind {
            case .source:
                SourceEditor(
                    committedText,
                    language: languageCache.language(
                        for: documentURL,
                        revision: tab.documentRevision,
                        text: { tab.text }
                    ),
                    configuration: configuration,
                    state: $editorState,
                    coordinators: [editorInput]
                )
            case .plainText:
                PlainTextEditor(
                    text: tab.text,
                    font: font,
                    textColor: theme.text.color,
                    backgroundColor: theme.background,
                    insertionPointColor: theme.insertionPoint,
                    isEditable: isEditable,
                    navigationTarget: pendingNavigationTarget,
                    onConsumeNavigation: { id in
                        model.consumePendingEditorNavigation(id: id)
                    },
                    onFocus: {
                        model.focusPane(pane)
                    },
                    onEdit: commitText
                )
            }
        }
        .accessibilityLabel("\(tab.displayName) 编辑器")
        .onAppear {
            editorInput.onFocus = {
                model.focusPane(pane)
            }
            editorInput.onControllerReady = { controller in
                applyPendingNavigation(to: controller)
            }
            if let controller = editorInput.controller {
                applyPendingNavigation(to: controller)
            }
        }
        .onChange(of: pane) { newPane in
            editorInput.onFocus = {
                model.focusPane(newPane)
            }
        }
        .onChange(of: model.pendingEditorNavigation) { _ in
            if let controller = editorInput.controller {
                applyPendingNavigation(to: controller)
            }
        }
    }

    private var pendingNavigationTarget: EditorNavigationTarget? {
        guard pane == model.focusedPane,
              let target = model.pendingEditorNavigation,
              target.fileURL == documentURL.standardizedFileURL else {
            return nil
        }
        return target
    }

    private func applyPendingNavigation(to controller: TextViewController) {
        guard tab.documentEditorKind == .source,
              let target = pendingNavigationTarget else {
            return
        }
        let range = target.utf16Range(in: tab.text)
        let position = CursorPosition(range: range)
        editorState.cursorPositions = [position]
        controller.setCursorPositions([position], scrollToVisible: true)
        model.consumePendingEditorNavigation(id: target.id)
    }

    private var committedText: Binding<String> {
        let commit = commitText
        return Binding(get: { tab.text }, set: { _ in
            DispatchQueue.main.async {
                guard let textView = editorInput.controller?.textView, !textView.hasMarkedText() else { return }
                commit(textView.string)
            }
        })
    }

    private var commitText: (String) -> Void {
        let revision = tab.documentRevision
        return { text in
            guard isEditable, tab.documentURL == documentURL, tab.documentRevision == revision else { return }
            model.focusPane(pane)
            if tab.text.utf8.count != text.utf8.count || tab.text != text {
                tab.text = text
            }
        }
    }

    private var theme: EditorTheme {
        EditorThemes.effectiveTheme(
            selected: model.selectedTheme,
            appearanceMode: appearanceMode,
            colorScheme: colorScheme
        )
    }

    private var font: NSFont {
        .monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    private var configuration: SourceEditorConfiguration {
        SourceEditorConfiguration(
            appearance: .init(
                theme: theme,
                font: font,
                wrapLines: true
            ),
            behavior: .init(
                isEditable: isEditable,
                isSelectable: true,
                indentOption: .spaces(count: 4)
            ),
            layout: .init(editorOverscroll: 0),
            peripherals: .init(
                showGutter: true,
                showMinimap: false,
                showReformattingGuide: false,
                showFoldingRibbon: false
            )
        )
    }
}

private final class DetectedLanguageCache {
    private var cachedKey: (URL, Int)?
    private var cachedLanguage: CodeLanguage?

    func language(
        for documentURL: URL,
        revision: Int,
        text: () -> String
    ) -> CodeLanguage {
        if let cachedKey, cachedKey.0 == documentURL, cachedKey.1 == revision, let cachedLanguage {
            return cachedLanguage
        }
        let content = text()
        let detected = CodeLanguage.detectLanguageFrom(
            url: documentURL,
            prefixBuffer: String(content.prefix(1_024)),
            suffixBuffer: String(content.suffix(1_024))
        )
        cachedKey = (documentURL, revision)
        cachedLanguage = detected
        return detected
    }
}

private final class EditorInput: TextViewCoordinator {
    private(set) weak var controller: TextViewController?
    var onControllerReady: ((TextViewController) -> Void)?
    var onFocus: (() -> Void)?
    private var eventMonitor: Any?

    deinit {
        removeEventMonitor()
    }

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        installEventMonitor()
        let ready = onControllerReady
        DispatchQueue.main.async {
            ready?(controller)
        }
    }

    func destroy() {
        removeEventMonitor()
        controller = nil
        onControllerReady = nil
        onFocus = nil
    }

    private func installEventMonitor() {
        removeEventMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            self?.handleEvent(event)
            return event
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func handleEvent(_ event: NSEvent) {
        guard let controller,
              let window = controller.view.window,
              event.window === window else {
            return
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let contentView = window.contentView {
                let pointInSuperview = contentView.superview?.convert(event.locationInWindow, from: nil)
                    ?? event.locationInWindow
                if let hitView = contentView.hitTest(pointInSuperview),
                   hitView === controller.view || hitView.isDescendant(of: controller.view) {
                    onFocus?()
                }
            }
        case .keyDown:
            if event.keyCode == 48 {
                DispatchQueue.main.async { [weak self] in
                    self?.syncFocusIfFirstResponder()
                }
            } else {
                syncFocusIfFirstResponder()
            }
        default:
            break
        }
    }

    private func syncFocusIfFirstResponder() {
        guard let controller,
              let window = controller.view.window,
              let firstResponder = window.firstResponder as? NSView else {
            return
        }
        if firstResponder === controller.view || firstResponder.isDescendant(of: controller.view) {
            onFocus?()
        }
    }
}
