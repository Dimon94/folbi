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

struct ContentView: View {
    @ObservedObject var model: WorkspaceModel

    /// 预览模式开关（spec #10 §2）：视图层状态，值为正在预览的文档 URL，不进入 WorkspaceModel。
    /// 切换文档后 URL 不再匹配即回到编辑模式；onChange 再清空，切回旧文档也不恢复预览（不做按文档记忆）。
    @State private var previewingDocumentURL: URL?
    /// 历史模式开关（spec #42 §2、#45）：视图层状态，值为进入历史视图时的 GitHistoryModel 句柄。
    /// 进入历史视图时由 model.gitHistory 重建并拉取第一页；切回编辑器时恢复进入前状态。
    @State private var historyModel: GitHistoryModel?
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme

    private var isPreviewing: Bool {
        previewingDocumentURL != nil && previewingDocumentURL == model.documentURL
    }

    private var isShowingHistory: Bool {
        historyModel != nil
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if model.roots.isEmpty {
                    EmptySidebar(model: model)
                } else {
                    FolderTreeView(model: model)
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

                            if let historyModel = historyModel {
                                GitHistoryView(model: historyModel)
                            }
                        }
                    } else if let historyModel = historyModel {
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

            if model.documentURL != nil {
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

            if model.gitHistory != nil {
                ToolbarItem(placement: .automatic) {
                    Button {
                        toggleHistory()
                    } label: {
                        Label(isShowingHistory ? "编辑" : "历史",
                              systemImage: isShowingHistory ? "pencil" : "clock")
                    }
                    // spec #42 §1 裁定入口不配快捷键；help 不再暗示不存在的 ⌘⇧H。
                    .help(isShowingHistory ? "切回编辑器" : "切换到历史视图")
                    .accessibilityAddTraits(isShowingHistory ? [.isSelected] : [])
                }
            }
        }
        .onChange(of: model.currentContent) { content in
            previewingDocumentURL = nil
            if case .readOnlyPreview = content {
                historyModel = nil
            }
        }
        .onChange(of: model.gitHistory.map { ObjectIdentifier($0) }) { _ in
            historyModel = nil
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
        guard MarkdownPreviewability.isPreviewable(documentURL: model.documentURL) else { return }
        if isPreviewing {
            previewingDocumentURL = nil
        } else {
            // 编辑器保持挂载但不可见，先交出键盘焦点，避免按键落入不可见编辑器。
            historyModel = nil
            NSApp.keyWindow?.makeFirstResponder(nil)
            previewingDocumentURL = model.documentURL
        }
    }

    /// 编辑/历史双向切换：工具栏按钮。
    private func toggleHistory() {
        if isShowingHistory {
            historyModel = nil
        } else if let gitHistory = model.gitHistory {
            // 进入历史视图时刷新一次：重置浏览状态并拉取第一页。
            gitHistory.enterHistory()
            historyModel = gitHistory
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
    @State private var isShowingSaveErrorPopover = false

    var body: some View {
        HStack(spacing: 8) {
            Text(documentURL.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(documentURL.path)
            Spacer(minLength: 8)
            if model.hasExternalConflict {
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
            } else if let error = model.automaticSaveError {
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
            } else if model.isDirty {
                Text("未保存")
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .onChange(of: model.automaticSaveError) { error in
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
    @Environment(\.appearanceMode) private var appearanceMode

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
            return appearanceMode.usesBrandSkin ? BrandPalette.primaryAction : Color.accentColor
        case .secondary:
            return appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return (appearanceMode.usesBrandSkin ? BrandPalette.primaryAction : Color.accentColor).opacity(0.14)
        case .secondary:
            return appearanceMode.usesBrandSkin ? BrandPalette.surface : Color(nsColor: .controlBackgroundColor)
        }
    }

    private var borderColor: Color {
        appearanceMode.usesBrandSkin ? BrandPalette.divider : Color(nsColor: .separatorColor)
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
