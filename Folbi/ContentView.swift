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
    @ObservedObject var model: WorkspaceModel

    @State private var detailMode = DetailViewModeState()
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme

    private var isPreviewing: Bool {
        detailMode.isPreviewing(documentURL: model.documentURL)
    }

    private var isShowingHistory: Bool {
        detailMode.isShowingHistory
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if model.roots.isEmpty {
                    EmptySidebar(model: model)
                } else {
                    FolderTreeView(model: model) {
                        detailMode.exitHistory()
                    }
                    .accessibilityLabel("文件树")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color.clear)
        } detail: {
            VStack(spacing: 0) {
                if let notice = model.unsupportedSelectionNotice {
                    UnsupportedSelectionNoticeBar(
                        notice: notice,
                        onOpenInDefaultApp: { model.openInDefaultApp(notice.url) },
                        onRevealInFinder: { model.revealInFinder(notice.url) },
                        onDismiss: { model.dismissUnsupportedSelectionNotice() }
                    )
                }

                Group {
                    if let documentURL = model.documentURL {
                        ZStack {
                            VStack(spacing: 0) {
                                ZStack {
                                    // 编辑器在预览/历史期间保持挂载（保住光标与撤销栈），只隐藏并让出交互。
                                    EditorPane(model: model, documentURL: documentURL)
                                        .id(model.documentRevision)
                                        .opacity(isPreviewing ? 0 : 1)
                                        .allowsHitTesting(!isPreviewing)
                                        .accessibilityHidden(isPreviewing)
                                    if isPreviewing {
                                        MarkdownPreviewView(
                                            text: model.text,
                                            background: Color(nsColor: EditorThemes.theme(model.selectedTheme, colorScheme: colorScheme).background),
                                            brandSkinEnabled: appearanceMode.usesBrandSkin,
                                            documentURL: documentURL,
                                            rootURL: model.root(containing: documentURL)?.url
                                        )
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                                Divider()
                                    .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)

                                DocumentStatusBar(model: model, documentURL: documentURL)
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
                    } else if case .image(let url) = model.currentContent {
                        ImagePanel(url: url, brandSkinEnabled: appearanceMode.usesBrandSkin)
                            .id(url)
                    } else if case .readOnlyPreview(let url, let format) = model.currentContent {
                        FilePreviewView(url: url, format: format)
                            .id(url)
                    } else {
                        EmptyEditor(model: model)
                            .id(model.roots.isEmpty)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
        }
        .navigationSplitViewStyle(.balanced)
        .background(appearanceMode.usesBrandSkin ? BrandPalette.window : Color.clear)
        .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary)
        .tint(appearanceMode.usesBrandSkin ? BrandPalette.primaryAction : nil)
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

            if !isShowingHistory {
                if model.documentURL != nil {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            Task {
                                _ = await model.save()
                            }
                        } label: {
                            Label("保存", systemImage: "square.and.arrow.down")
                        }
                        .disabled(!model.isDirty)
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

                if MarkdownPreviewability.isPreviewable(documentURL: model.documentURL) {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            togglePreview()
                        } label: {
                            Label(isPreviewing ? "编辑" : "预览",
                                  systemImage: isPreviewing ? "pencil" : "eye")
                        }
                        .help("切换预览（⌘⇧V）")
                    }
                }
            }

            if isShowingHistory || model.gitHistory != nil {
                ToolbarItem(placement: .automatic) {
                    Button {
                        toggleHistory()
                    } label: {
                        Label(isShowingHistory ? "退出历史" : "历史",
                              systemImage: isShowingHistory ? "arrow.uturn.backward" : "clock")
                    }
                    // spec #42 §1 裁定入口不配快捷键；help 不再暗示不存在的 ⌘⇧H。
                    .help(isShowingHistory ? "退出历史视图" : "切换到历史视图")
                    .accessibilityAddTraits(isShowingHistory ? [.isSelected] : [])
                }
            }
        }
        .onChange(of: model.currentContent) { content in
            detailMode.handleContentChange(content)
        }
        .onChange(of: model.gitHistory.map { ObjectIdentifier($0) }) { _ in
            detailMode.handleGitHistoryChange(model.gitHistory)
        }
        .onAppear {
            Task {
                await model.restoreRootFoldersAtLaunch()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleMarkdownPreview)) { _ in
            togglePreview()
        }
    }

    /// 编辑/预览双向切换：工具栏按钮与 View 菜单通知共用同一入口。
    private func togglePreview() {
        if detailMode.togglePreview(documentURL: model.documentURL) {
            model.flushLiveEditorText()
            // 编辑器保持挂载但不可见，先交出键盘焦点，避免按键落入不可见编辑器。
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    /// 编辑/历史双向切换：工具栏按钮。
    private func toggleHistory() {
        if let gitHistory = detailMode.toggleHistory(gitHistory: model.gitHistory) {
            NSApp.keyWindow?.makeFirstResponder(nil)
            // 进入历史视图时刷新一次：重置浏览状态并拉取第一页。
            gitHistory.enterHistory()
        }
    }
}

private struct UnsupportedSelectionNoticeBar: View {
    let notice: UnsupportedSelectionNotice
    let onOpenInDefaultApp: () -> Void
    let onRevealInFinder: () -> Void
    let onDismiss: () -> Void
    @Environment(\.appearanceMode) private var appearanceMode

    private var primaryColor: Color {
        appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary
    }

    private var secondaryColor: Color {
        appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary
    }

    private var dividerColor: Color {
        appearanceMode.usesBrandSkin ? BrandPalette.divider : Color(nsColor: .separatorColor)
    }

    private var backgroundColor: Color {
        appearanceMode.usesBrandSkin
            ? BrandPalette.layeredSurface.opacity(0.75)
            : Color(nsColor: .controlBackgroundColor)
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)

            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(secondaryColor)
                        .accessibilityHidden(true)

                    (Text("\(notice.fileName): ")
                        .fontWeight(.medium)
                        .foregroundColor(primaryColor)
                     + Text(notice.reason)
                        .foregroundColor(secondaryColor))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .help("\(notice.fileName): \(notice.reason)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 10) {
                    Button("用默认应用打开", action: onOpenInDefaultApp)
                        .buttonStyle(.plain)
                        .fontWeight(.medium)
                        .foregroundStyle(primaryColor)

                    Rectangle()
                        .fill(dividerColor)
                        .frame(width: 1, height: 12)
                        .accessibilityHidden(true)

                    Button("在 Finder 中显示", action: onRevealInFinder)
                        .buttonStyle(.plain)
                        .fontWeight(.medium)
                        .foregroundStyle(primaryColor)

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(secondaryColor)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                    .help("关闭提示")
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(backgroundColor)

            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)
        }
    }
}

private struct EmptySidebar: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.appearanceMode) private var appearanceMode

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.title)
                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                .accessibilityHidden(true)
            Button("打开文件夹…") {
                model.chooseFolder()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 420)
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

/// 文档状态栏：路径 + 未保存/外部冲突提示。编辑与预览两种模式下都保持可见。
private struct DocumentStatusBar: View {
    @ObservedObject var model: WorkspaceModel
    let documentURL: URL
    @Environment(\.appearanceMode) private var appearanceMode

    var body: some View {
        HStack(spacing: 8) {
            Text(documentURL.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(documentURL.path)
            Spacer()
            if model.hasExternalConflict {
                Label("磁盘内容已变化", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if model.isDirty {
                if let error = model.automaticSaveError {
                    Label("自动保存失败", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help("\(error) 按 ⌘S 手动保存。")
                } else {
                    Text("未保存")
                        .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}

private struct EditorPane: View {
    @ObservedObject var model: WorkspaceModel
    let documentURL: URL

    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme
    @State private var editorState = SourceEditorState()
    @State private var editorInput = EditorInput()
    @State private var languageCache = LanguageCache()

    var body: some View {
        makeEditor()
            .accessibilityLabel("\(model.documentDisplayName) 编辑器")
    }

    private func makeEditor() -> some View {
        let revision = model.documentRevision
        let language = languageCache.language(for: documentURL, revision: revision) { model.text }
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
        let revision = model.documentRevision
        return Binding(get: { model.text }, set: { _ in
            DispatchQueue.main.async {
                guard model.documentURL == documentURL, model.documentRevision == revision,
                      let textView = editorInput.controller?.textView, !textView.hasMarkedText() else { return }
                model.noteCommittedEdit(for: documentURL, revision: revision)
            }
        })
    }

    private var configuration: SourceEditorConfiguration {
        SourceEditorConfiguration(
            appearance: .init(
                theme: EditorThemes.effectiveTheme(
                    selected: model.selectedTheme,
                    appearanceMode: appearanceMode,
                    colorScheme: colorScheme
                ),
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                // 超长行软换行（issue #48）：false 时内容随最长行横向扩展，溢出 UI 边界。
                wrapLines: true
            ),
            behavior: .init(
                isEditable: true,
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

private final class LanguageCache {
    private var cachedURL: URL?
    private var cachedRevision: Int?
    private var cachedLanguage: CodeLanguage?

    func language(for url: URL, revision: Int, text: () -> String) -> CodeLanguage {
        if cachedURL == url, cachedRevision == revision, let cachedLanguage {
            return cachedLanguage
        }
        let sample = text()
        let detected = CodeLanguage.detectLanguageFrom(
            url: url,
            prefixBuffer: String(sample.prefix(1_024)),
            suffixBuffer: String(sample.suffix(1_024))
        )
        cachedURL = url
        cachedRevision = revision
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
