import AppKit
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

enum DetailViewSegment: Hashable, Identifiable {
    case content
    case markdownPreview
    case gitHistory

    var id: Self { self }

    func title(documentURL: URL?) -> String {
        switch self {
        case .content:
            return documentURL != nil ? "编辑" : "文件"
        case .markdownPreview:
            return "预览"
        case .gitHistory:
            return "历史"
        }
    }

    static func available(content: WorkspaceContent?, hasGitHistory: Bool) -> [DetailViewSegment] {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        var segments: [DetailViewSegment] = [.content]
        if MarkdownPreviewability.isPreviewable(documentURL: documentURL) {
            segments.append(.markdownPreview)
        }
        if hasGitHistory {
            segments.append(.gitHistory)
        }
        return segments
    }
}

enum DetailViewMode {
    case content
    case markdownPreview(URL)
    case gitHistory(GitHistoryModel)

    var isShowingHistory: Bool {
        if case .gitHistory = self {
            return true
        }
        return false
    }

    var historyModel: GitHistoryModel? {
        if case .gitHistory(let model) = self {
            return model
        }
        return nil
    }

    var showsDocumentToolbarItems: Bool {
        !isShowingHistory
    }

    func isPreviewing(documentURL: URL?) -> Bool {
        guard case .markdownPreview(let previewURL) = self,
              let documentURL else {
            return false
        }
        return previewURL == documentURL
    }

    func activeSegment(content: WorkspaceContent?, hasGitHistory: Bool) -> DetailViewSegment {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        switch self {
        case .content:
            return .content
        case .markdownPreview(let url):
            guard url == documentURL,
                  MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
                return .content
            }
            return .markdownPreview
        case .gitHistory:
            return hasGitHistory ? .gitHistory : .content
        }
    }

    @MainActor
    mutating func select(
        segment: DetailViewSegment,
        content: WorkspaceContent?,
        gitHistory: GitHistoryModel?,
        resignFirstResponder: () -> Void
    ) {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        switch segment {
        case .content:
            self = .content
        case .markdownPreview:
            guard let documentURL,
                  MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
                return
            }
            if case .markdownPreview(let currentURL) = self, currentURL == documentURL {
                return
            }
            resignFirstResponder()
            self = .markdownPreview(documentURL)
        case .gitHistory:
            guard let gitHistory else {
                return
            }
            if case .gitHistory(let currentHistory) = self, currentHistory === gitHistory {
                return
            }
            resignFirstResponder()
            gitHistory.enterHistory()
            self = .gitHistory(gitHistory)
        }
    }

    @MainActor
    mutating func toggleMarkdownPreview(
        content: WorkspaceContent?,
        resignFirstResponder: () -> Void
    ) {
        guard case .document(let documentURL) = content,
              MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
            return
        }
        if isPreviewing(documentURL: documentURL) {
            self = .content
        } else {
            resignFirstResponder()
            self = .markdownPreview(documentURL)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: WorkspaceModel

    @State private var detailMode: DetailViewMode = .content
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme

    private var isPreviewing: Bool {
        detailMode.isPreviewing(documentURL: model.documentURL)
    }

    private var isShowingHistory: Bool {
        detailMode.isShowingHistory
    }

    private var availableSegments: [DetailViewSegment] {
        DetailViewSegment.available(
            content: model.currentContent,
            hasGitHistory: model.gitHistory != nil
        )
    }

    private var detailSegmentBinding: Binding<DetailViewSegment> {
        Binding(
            get: {
                detailMode.activeSegment(
                    content: model.currentContent,
                    hasGitHistory: model.gitHistory != nil
                )
            },
            set: { segment in
                detailMode.select(
                    segment: segment,
                    content: model.currentContent,
                    gitHistory: model.gitHistory,
                    resignFirstResponder: resignFirstResponder
                )
            }
        )
    }

    private var modeSwitcherHelpText: String {
        availableSegments.contains(.markdownPreview) ? "切换视图模式（预览：⌘⇧V）" : "切换视图模式"
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if model.roots.isEmpty {
                    EmptySidebar(model: model)
                } else {
                    FolderTreeView(model: model) {
                        detailMode = .content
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

            if model.documentURL != nil && detailMode.showsDocumentToolbarItems {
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

            if availableSegments.count > 1 {
                ToolbarItem(placement: .automatic) {
                    Picker("视图模式", selection: detailSegmentBinding) {
                        ForEach(availableSegments) { segment in
                            Text(segment.title(documentURL: model.documentURL))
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
        .onChange(of: model.currentContent) { _ in
            detailMode = .content
        }
        .onChange(of: model.gitHistory.map { ObjectIdentifier($0) }) { _ in
            detailMode = .content
        }
        .onAppear {
            Task {
                await model.restoreRootFoldersAtLaunch()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleMarkdownPreview)) { _ in
            detailMode.toggleMarkdownPreview(
                content: model.currentContent,
                resignFirstResponder: resignFirstResponder
            )
        }
    }

    private func resignFirstResponder() {
        NSApp.keyWindow?.makeFirstResponder(nil)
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

    var body: some View {
        SourceEditor(
            committedText,
            language: .detectLanguageFrom(
                url: documentURL,
                prefixBuffer: String(model.text.prefix(1_024)),
                suffixBuffer: String(model.text.suffix(1_024))
            ),
            configuration: configuration,
            state: $editorState,
            coordinators: [editorInput]
        )
        .accessibilityLabel("\(model.documentDisplayName) 编辑器")
    }

    private var committedText: Binding<String> {
        let revision = model.documentRevision
        return Binding(get: { model.text }, set: { _ in
            DispatchQueue.main.async {
                guard model.documentURL == documentURL, model.documentRevision == revision,
                      let textView = editorInput.controller?.textView, !textView.hasMarkedText() else { return }
                let text = textView.string
                if model.text != text {
                    model.text = text
                }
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

private final class EditorInput: TextViewCoordinator {
    private(set) weak var controller: TextViewController?

    func prepareCoordinator(controller: TextViewController) {
        self.controller = controller
    }

    func destroy() {
        controller = nil
    }
}
