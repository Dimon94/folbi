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

struct ContentView: View {
    let model: WorkspaceModel
    @ObservedObject private var tree: WorkspaceTreeState
    @ObservedObject private var status: DocumentStatusState
    private let historyToggle: AnyPublisher<Void, Never>
    private let focusWindow: @MainActor () -> NSWindow?

    init(
        model: WorkspaceModel,
        historyToggle: AnyPublisher<Void, Never> = Empty<Void, Never>().eraseToAnyPublisher(),
        focusWindow: @escaping @MainActor () -> NSWindow? = { NSApp?.keyWindow ?? NSApp?.mainWindow }
    ) {
        self.model = model
        _tree = ObservedObject(wrappedValue: model.tree)
        _status = ObservedObject(wrappedValue: model.status)
        self.historyToggle = historyToggle
        self.focusWindow = focusWindow
    }

    @State private var detailMode: DetailViewMode = .content
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme

    private var isPreviewing: Bool {
        detailMode.isPreviewing(documentURL: status.documentURL)
    }

    private var isShowingHistory: Bool {
        detailMode.isShowingHistory
    }

    private var availableSegments: [DetailViewSegment] {
        DetailViewSegment.available(
            content: status.currentContent,
            hasGitHistory: tree.gitHistory != nil
        )
    }

    private var detailSegmentBinding: Binding<DetailViewSegment> {
        Binding(
            get: {
                detailMode.activeSegment(
                    content: status.currentContent,
                    hasGitHistory: tree.gitHistory != nil
                )
            },
            set: { segment in
                detailMode.select(
                    segment: segment,
                    content: status.currentContent,
                    gitHistory: tree.gitHistory,
                    resignFirstResponder: { resignEditorFocus() }
                )
            }
        )
    }

    private var modeSwitcherHelpText: String {
        availableSegments.contains(.markdownPreview) ? "切换视图模式（预览：⌘⇧V）" : "切换视图模式"
    }

    private var surfaceTheme: SurfaceTheme {
        SurfaceTheme.resolve(
            appearanceMode: appearanceMode,
            selectedTheme: status.selectedTheme,
            colorScheme: colorScheme
        )
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if tree.roots.isEmpty {
                    EmptySidebar(model: model)
                } else {
                    VStack(spacing: 0) {
                        FolderTreeView(model: model, tree: tree) {
                            detailMode = .content
                        }
                            .accessibilityLabel("文件树")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider()
                            .overlay(surfaceTheme.divider)

                        SidebarFooter(model: model)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceTheme.isBrandSkin ? surfaceTheme.layeredSurface : Color.clear)
        } detail: {
            Group {
                if let documentURL = status.documentURL {
                    ZStack {
                        VStack(spacing: 0) {
                            ZStack {
                                // 编辑器在预览/历史期间保持挂载（保住光标与撤销栈），只隐藏并让出交互。
                                EditorPane(
                                    model: model,
                                    status: status,
                                    buffer: model.buffer,
                                    documentURL: documentURL,
                                    isEditable: !isPreviewing && !isShowingHistory
                                )
                                    .id(status.documentRevision)
                                    .opacity(isPreviewing ? 0 : 1)
                                    .allowsHitTesting(!isPreviewing)
                                    .accessibilityHidden(isPreviewing)
                                if isPreviewing {
                                    MarkdownPreviewPane(
                                        buffer: model.buffer,
                                        documentURL: documentURL,
                                        rootURL: model.root(containing: documentURL)?.url
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                            Divider()
                                .overlay(surfaceTheme.divider)

                            DocumentStatusBar(model: model, status: status, documentURL: documentURL)
                        }
                        .opacity(isShowingHistory ? 0 : 1)
                        .allowsHitTesting(!isShowingHistory)
                        .accessibilityHidden(isShowingHistory)

                        if let historyModel = detailMode.historyModel {
                            GitHistoryView(model: historyModel)
                        }
                    }
                } else if let historyModel = detailMode.historyModel {
                    GitHistoryView(model: historyModel)
                } else if case .image(let url) = status.currentContent {
                    ImagePanel(url: url)
                        .id(url)
                } else if case .readOnlyPreview(let url, let format) = status.currentContent {
                    PreviewShellView(
                        url: url,
                        format: format,
                        revision: status.previewRevision,
                        onReload: model.reloadActivePreview
                    )
                    .id(url)
                } else if case .unsupportedFile(let url, let reason) = status.currentContent {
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
                } else {
                    EmptyEditor(model: model, tree: tree)
                        .id(tree.roots.isEmpty)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : Color.clear)
            .overlay(alignment: .bottom) {
                if let trashRecord = status.pendingTrashUndo {
                    TrashUndoBanner(
                        itemName: trashRecord.itemName,
                        usesBrandSkin: surfaceTheme.isBrandSkin
                    ) {
                        Task {
                            _ = await model.undoTrash(trashRecord)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, (status.documentURL != nil || status.previewURL != nil) ? 38 : 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.2), value: status.pendingTrashUndo?.id)
        }
        .navigationSplitViewStyle(.balanced)
        .background(surfaceTheme.isBrandSkin ? surfaceTheme.windowBackground : Color.clear)
        .foregroundStyle(surfaceTheme.primaryText)
        .tint(surfaceTheme.isBrandSkin ? surfaceTheme.accent : nil)
        .environment(\.surfaceTheme, surfaceTheme)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    Button("添加文件夹到侧边栏…") {
                        model.chooseFolderToAdd()
                    }

                    Button(tree.roots.isEmpty ? "打开文件夹…" : "打开并替换文件夹…") {
                        model.chooseFolder()
                    }

                    if !tree.recentFolders.isEmpty {
                        Divider()

                        Section("最近文件夹") {
                            ForEach(tree.recentFolders.menuItems) { folder in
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

            if status.documentURL != nil && detailMode.showsDocumentToolbarItems {
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task {
                            _ = await model.save()
                        }
                    } label: {
                        Label("保存", systemImage: "square.and.arrow.down")
                    }
                    .disabled(!status.canSave)
                    .help("保存当前文件（⌘S）")
                }

                if !appearanceMode.usesBrandSkin {
                    ToolbarItem(placement: .automatic) {
                        Picker("主题", selection: Binding(
                            get: { status.selectedTheme },
                            set: { model.selectedTheme = $0 }
                        )) {
                            ForEach(EditorThemeName.allCases) { theme in
                                Text(theme.rawValue).tag(theme)
                            }
                        }
                        .pickerStyle(.menu)
                        .help("编辑器主题")
                    }
                }
            }

            if availableSegments.count > 1 {
                ToolbarItem(placement: .automatic) {
                    Picker("视图模式", selection: detailSegmentBinding) {
                        ForEach(availableSegments) { segment in
                            Text(segment.title(documentURL: status.documentURL))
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
        .onChange(of: status.currentContent) { _ in
            detailMode = .content
        }
        .onChange(of: tree.gitHistory.map { ObjectIdentifier($0) }) { _ in
            if case .gitHistory(let currentHistory) = detailMode,
               tree.gitHistory.map(ObjectIdentifier.init) != ObjectIdentifier(currentHistory) {
                detailMode = .content
            }
        }
        .onAppear {
            Task {
                await model.restoreRootFoldersAtLaunch()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleMarkdownPreview)) { _ in
            detailMode.toggleMarkdownPreview(
                content: status.currentContent,
                resignFirstResponder: { resignEditorFocus() }
            )
        }
        .onReceive(historyToggle) { _ in
            toggleHistory()
        }
    }

    @MainActor
    static func resignEditorFocus(in window: NSWindow? = nil) {
        (window ?? NSApp?.keyWindow ?? NSApp?.mainWindow)?.makeFirstResponder(nil)
    }

    @MainActor
    private func resignEditorFocus() {
        model.flushLiveEditorText()
        Self.resignEditorFocus(in: focusWindow())
    }

    @MainActor
    private func toggleHistory() {
        if detailMode.isShowingHistory {
            detailMode = .content
        } else {
            detailMode.select(
                segment: .gitHistory,
                content: status.currentContent,
                gitHistory: tree.gitHistory,
                resignFirstResponder: { resignEditorFocus() }
            )
        }
    }
}

private struct MarkdownPreviewPane: View {
    @ObservedObject var buffer: DocumentBufferState
    let documentURL: URL
    let rootURL: URL?

    var body: some View {
        MarkdownPreviewView(
            text: buffer.text,
            documentURL: documentURL,
            rootURL: rootURL
        )
    }
}

private struct TrashUndoBanner: View {
    let itemName: String
    let usesBrandSkin: Bool
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Text("已将“\(itemName)”移到废纸篓")
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(usesBrandSkin ? BrandPalette.primaryText : Color.primary)
            Button("撤销", action: onUndo)
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .foregroundStyle(usesBrandSkin ? BrandPalette.primaryAction : Color.accentColor)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background {
            if usesBrandSkin {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(BrandPalette.surface)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    usesBrandSkin ? BrandPalette.divider : Color(nsColor: .separatorColor),
                    lineWidth: 1
                )
        }
        .shadow(color: Color.black.opacity(usesBrandSkin ? 0.08 : 0.14), radius: 10, x: 0, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已将“\(itemName)”移到废纸篓")
    }
}

private struct EmptySidebar: View {
    let model: WorkspaceModel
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
    let model: WorkspaceModel
    @Environment(\.appearanceMode) private var appearanceMode

    var body: some View {
        Button {
            model.chooseFolderToAdd()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary)
                Text("添加文件夹…")
                    .font(.caption)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary)
                Spacer()
                Text("⌘⇧O")
                    .font(.caption2)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color(nsColor: .controlBackgroundColor))
        .help("添加文件夹到侧边栏（⌘⇧O）")
        .accessibilityLabel("添加文件夹到侧边栏")
    }
}

private struct EmptyEditor: View {
    let model: WorkspaceModel
    @ObservedObject var tree: WorkspaceTreeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entrancePolicy = EmptyStateEntrancePolicy()
    @State private var isIllustrationVisible = false

    var body: some View {
        VStack(spacing: 14) {
            Image(tree.roots.isEmpty
                  ? "OpenFolderEmptyStateIllustration"
                  : "ContentEmptyStateIllustration")
                .resizable()
                .scaledToFill()
                .frame(width: 220, height: 120)
                .clipped()
                .opacity(isIllustrationVisible ? 1 : 0)
                .offset(y: isIllustrationVisible ? 0 : 4)
                .accessibilityHidden(true)
            Text(tree.roots.isEmpty ? "打开一个文件夹开始" : "从左侧选择一个文件")
                .font(.title3)
            if tree.roots.isEmpty {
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

/// 文档状态栏：路径 + 未保存/外部冲突提示。编辑与预览两种模式下都保持可见。
private struct DocumentStatusBar: View {
    let model: WorkspaceModel
    @ObservedObject var status: DocumentStatusState
    let documentURL: URL
    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isShowingSaveErrorPopover = false

    var body: some View {
        HStack(spacing: 8) {
            Text(documentURL.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(documentURL.path)
            Spacer(minLength: 8)
            if status.hasExternalConflict {
                HStack(spacing: 6) {
                    Label("磁盘内容已变化", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    StatusBarActionButton(title: "覆盖磁盘", style: .primary) {
                        Task {
                            _ = await model.overwriteDiskFromBuffer()
                        }
                    }
                    StatusBarActionButton(title: "重新载入", style: .secondary) {
                        Task {
                            _ = await model.reloadFromDisk()
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if let error = status.automaticSaveError {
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
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("点击“重试保存”或按 ⌘S 手动保存。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(width: 280, alignment: .leading)
                    }
                    StatusBarActionButton(title: "重试保存", style: .primary) {
                        isShowingSaveErrorPopover = false
                        Task {
                            _ = await model.save()
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if status.isDirty {
                Text("未保存")
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .onChange(of: status.automaticSaveError) { error in
            if error == nil {
                isShowingSaveErrorPopover = false
            }
        }
    }
}

private struct StatusBarActionButton: View {
    enum Style {
        case primary
        case secondary
    }

    let title: String
    let style: Style
    let action: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .foregroundStyle(foregroundColor)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: style == .secondary ? 1 : 0)
                )
        }
        .buttonStyle(.plain)
    }

    private var foregroundColor: Color {
        switch style {
        case .primary:
            return surfaceTheme.accent
        case .secondary:
            return surfaceTheme.primaryText
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return surfaceTheme.accent.opacity(0.14)
        case .secondary:
            return surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : surfaceTheme.layeredSurface
        }
    }

    private var borderColor: Color {
        surfaceTheme.divider
    }
}

private struct EditorPane: View {
    let model: WorkspaceModel
    @ObservedObject var status: DocumentStatusState
    @ObservedObject var buffer: DocumentBufferState
    let documentURL: URL
    let isEditable: Bool

    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme
    @State private var editorState = SourceEditorState()
    @State private var editorInput = EditorInput()
    @State private var languageCache = DetectedLanguageCache()

    var body: some View {
        makeEditor()
            .accessibilityLabel("\(status.documentDisplayName) 编辑器")
    }

    private func makeEditor() -> some View {
        let revision = status.documentRevision
        let language = languageCache.language(for: documentURL, revision: revision) { buffer.text }
        editorInput.configure(model: model, documentRevision: revision)
        return SourceEditor(
            committedText,
            language: language,
            configuration: configuration,
            state: $editorState,
            coordinators: [editorInput]
        )
    }

    private var committedText: Binding<String> {
        let revision = status.documentRevision
        return Binding(get: { buffer.text }, set: { _ in
            DispatchQueue.main.async {
                guard isEditable, status.documentURL == documentURL, status.documentRevision == revision,
                      let textView = editorInput.controller?.textView, !textView.hasMarkedText() else { return }
                model.noteCommittedEdit(for: documentURL, revision: revision)
            }
        })
    }

    private var configuration: SourceEditorConfiguration {
        SourceEditorConfiguration(
            appearance: .init(
                theme: EditorThemes.effectiveTheme(
                    selected: status.selectedTheme,
                    appearanceMode: appearanceMode,
                    colorScheme: colorScheme
                ),
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                // 超长行软换行（issue #48）：false 时内容随最长行横向扩展，溢出 UI 边界。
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
    private weak var model: WorkspaceModel?
    private var documentRevision: Int?

    func configure(model: WorkspaceModel, documentRevision: Int) {
        if self.model === model, self.documentRevision == documentRevision {
            return
        }
        self.model = model
        self.documentRevision = documentRevision
        if let controller {
            registerProvider(for: controller)
        }
    }

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
        registerProvider(for: controller)
    }

    func destroy() {
        let model = self.model
        let revision = self.documentRevision
        controller = nil
        guard let model, let revision else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                model.clearLiveTextProvider(forDocumentRevision: revision)
            }
        } else {
            Task { @MainActor in
                model.clearLiveTextProvider(forDocumentRevision: revision)
            }
        }
    }

    private func registerProvider(for controller: TextViewController) {
        guard let model, let revision = documentRevision else { return }
        let provider: @MainActor () -> String? = { [weak controller] in
            controller?.textView.string
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                model.registerLiveTextProvider(provider, forDocumentRevision: revision)
            }
        } else {
            Task { @MainActor in
                model.registerLiveTextProvider(provider, forDocumentRevision: revision)
            }
        }
    }
}
