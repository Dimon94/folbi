import AppKit
import SwiftUI

// COORD: repo://Folbi/GitHistoryView.swift
// POS: 历史视图模块；只读 GitHistoryModel，不写 .git 或工作区。剪贴板写入只来自右键菜单动作。
// TEST: repo://FolbiTests/GitHistoryViewTests.swift

/// 提交列表滚动分页的触发锚点。末项出现时加载下一页，直到历史末尾。
private struct LoadMoreAnchor: View {
    let action: () -> Void

    var body: some View {
        Color.clear
            .frame(height: 1)
            .onAppear(perform: action)
    }
}

/// 栏内居中占位：图标加一行说明。模块内共用（本文件与 repo://Folbi/InlineDiffView.swift）。
struct HistoryColumnPlaceholder: View {
    let message: String
    let systemImage: String
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(surfaceTheme.secondaryText)
                .accessibilityHidden(true)
            Text(message)
                .font(.title3)
                .foregroundStyle(surfaceTheme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceTheme.primarySurface)
    }
}

private struct HistoryListSelectionBackground: NSViewRepresentable {
    let isSelected: Bool
    let usesBrandSkin: Bool
    let selectionColor: Color

    func makeNSView(context: Context) -> HistoryListSelectionBackgroundView {
        HistoryListSelectionBackgroundView()
    }

    func updateNSView(_ nsView: HistoryListSelectionBackgroundView, context: Context) {
        nsView.update(isSelected: isSelected, usesBrandSkin: usesBrandSkin, selectionColor: selectionColor)
    }
}

final class HistoryListSelectionBackgroundView: NSView {
    private var usesBrandSkin = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateRowHighlight()
    }

    func update(isSelected: Bool, usesBrandSkin: Bool, selectionColor: Color = BrandPalette.selection) {
        self.usesBrandSkin = usesBrandSkin
        layer?.backgroundColor = usesBrandSkin && isSelected
            ? NSColor(selectionColor).cgColor
            : NSColor.clear.cgColor
        updateRowHighlight()
    }

    private func updateRowHighlight() {
        var ancestor = superview
        while let view = ancestor {
            if let row = view as? NSTableRowView {
                row.selectionHighlightStyle = usesBrandSkin ? .none : .regular
                return
            }
            ancestor = view.superview
        }
    }
}

/// 三栏历史视图：提交列表｜变更文件｜差异。
/// 选中提交加载变更文件、选中文件按需加载该文件 patch，联动语义归 GitHistoryModel（#44）；
/// 本视图只做呈现与动作转发。
struct GitHistoryView: View {
    @ObservedObject var model: GitHistoryModel
    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var copiedCommitHash: String?

    /// 列表日期格式：短日期加短时间，配合等宽数字在提交行行尾右对齐（#47 排版打磨）。
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        HSplitView {
            commitListColumn
                .frame(minWidth: 220, idealWidth: 280, maxWidth: 400, maxHeight: .infinity)
                .overlay(alignment: .trailing) { columnDivider }
            detailArea
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceTheme.primarySurface)
    }

    private var detailArea: some View {
        VStack(spacing: 0) {
            if let commit = model.selectedCommit {
                commitMetadataBanner(commit)
            }
            HSplitView {
                changedFilesColumn
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 360, maxHeight: .infinity)
                    .overlay(alignment: .trailing) { columnDivider }
                diffColumn
                    .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commitMetadataBanner(_ commit: GitCommit) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(commit.subject)
                        .font(.headline)
                        .foregroundStyle(surfaceTheme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        Text(Self.authorDisplayText(for: commit))
                            .font(.caption)
                            .foregroundStyle(surfaceTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(surfaceTheme.isBrandSkin ? surfaceTheme.divider : Color.secondary.opacity(0.6))
                            .accessibilityHidden(true)
                        Text(Self.dateFormatter.string(from: commit.authorDate))
                            .font(.caption)
                            .foregroundStyle(surfaceTheme.secondaryText)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    Text(commit.hash)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(commit.hash)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(
                                    surfaceTheme.divider,
                                    lineWidth: 1
                                )
                        )
                        .frame(maxWidth: 260, alignment: .trailing)

                    Button {
                        copyCommitHash(commit.hash)
                    } label: {
                        Image(systemName: copiedCommitHash == commit.hash ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12))
                            .foregroundStyle(surfaceTheme.secondaryText)
                            .frame(width: 24, height: 24)
                            .background(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(
                                        surfaceTheme.divider,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help("复制完整 Hash")
                    .accessibilityLabel("复制完整 Hash")
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surfaceTheme.layeredSurface)

            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    // MARK: - 提交列表栏

    private var commitListColumn: some View {
        VStack(spacing: 0) {
            columnHeader("提交历史")

            if let commitsError = model.commitsError {
                inlineError(commitsError, retry: model.retryCommits)
            }

            if model.commits.isEmpty && model.isLoadingCommits {
                loadingPlaceholder("正在加载提交…")
            } else if model.commits.isEmpty && model.commitsError == nil {
                HistoryColumnPlaceholder(message: "暂无提交", systemImage: "clock")
            } else {
                // List 承担原生选中态、方向键导航与焦点环；选中经绑定转发给 GitHistoryModel。
                List(selection: Self.commitSelectionBinding(model: model)) {
                    ForEach(model.commits, id: \.hash) { commit in
                        commitRow(commit)
                            .tag(commit.hash)
                    }
                    if model.isLoadingCommits {
                        HStack {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets())
                    } else if model.hasMoreCommits && model.commitsError == nil {
                        LoadMoreAnchor {
                            model.loadNextPage()
                        }
                        .listRowInsets(EdgeInsets())
                        .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("提交列表")
                .scrollContentBackground(surfaceTheme.isBrandSkin ? .hidden : .automatic)
                .background(surfaceTheme.primarySurface)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// 提交行排版：主题一行、完整 hash 一行（过窄时中间截断，tooltip 与右键菜单可取完整值）、
    /// 作者名加右对齐等宽数字日期一行。长 hash/作者/主题均截断，不破坏行布局。
    private func commitRow(_ commit: GitCommit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(commit.subject)
                .font(.body)
                .lineLimit(1)
            Text(commit.hash)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(surfaceTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                Text(commit.authorName)
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.dateFormatter.string(from: commit.authorDate))
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            HistoryListSelectionBackground(
                isSelected: model.selectedCommit?.hash == commit.hash,
                usesBrandSkin: surfaceTheme.isBrandSkin,
                selectionColor: surfaceTheme.selection
            )
        )
        .help(Self.commitTooltip(for: commit))
        .contextMenu {
            Button("复制提交主题") {
                copyToPasteboard(commit.subject)
            }
            Button("复制完整 Hash") {
                copyToPasteboard(commit.hash)
            }
        }
    }

    // MARK: - 变更文件栏

    private var changedFilesColumn: some View {
        VStack(spacing: 0) {
            columnHeader("已更改文件（\(model.changedFiles.count)）")

            if let changedFilesError = model.changedFilesError {
                inlineError(changedFilesError, retry: model.retryChangedFiles)
            }

            if model.selectedCommit == nil {
                HistoryColumnPlaceholder(message: "选中提交后显示", systemImage: "doc.text")
            } else if model.isLoadingChangedFiles {
                loadingPlaceholder("正在加载变更文件…")
            } else if model.changedFiles.isEmpty {
                if model.changedFilesError == nil {
                    let placeholder = Self.emptyChangedFilesPlaceholder(for: model.selectedCommit)
                    HistoryColumnPlaceholder(message: placeholder.message, systemImage: placeholder.systemImage)
                }
            } else {
                List(selection: Self.fileSelectionBinding(model: model)) {
                    ForEach(model.changedFiles, id: \.path) { file in
                        fileRow(file)
                            .tag(file.path)
                    }
                }
                .accessibilityLabel("变更文件")
                .scrollContentBackground(surfaceTheme.isBrandSkin ? .hidden : .automatic)
                .background(surfaceTheme.primarySurface)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func fileRow(_ file: GitFileChange) -> some View {
        HStack(spacing: 6) {
            statusBadge(file.status)
            Text(displayPath(of: file))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            HistoryListSelectionBackground(
                isSelected: model.selectedFile?.path == file.path,
                usesBrandSkin: surfaceTheme.isBrandSkin,
                selectionColor: surfaceTheme.selection
            )
        )
        .help(displayPath(of: file))
        .contextMenu {
            Button("复制文件路径") {
                copyToPasteboard(file.path)
            }
        }
    }

    /// 重命名与复制显示「旧路径 → 新路径」，其余显示路径本身。
    private func displayPath(of file: GitFileChange) -> String {
        if let previousPath = file.previousPath {
            return "\(previousPath) → \(file.path)"
        }
        return file.path
    }

    /// 状态徽标：固定宽度使各行路径起始位置垂直对齐。
    private func statusBadge(_ status: GitFileChange.Status) -> some View {
        let label: String
        let color: Color
        switch status {
        case .added:
            label = "新增"
            color = Color(nsColor: .systemGreen)
        case .modified:
            label = "修改"
            color = Color(nsColor: .systemOrange)
        case .deleted:
            label = "删除"
            color = Color(nsColor: .systemRed)
        case .renamed:
            label = "重命名"
            color = Color(nsColor: .systemBlue)
        case .copied:
            label = "复制"
            color = Color(nsColor: .systemTeal)
        }
        return Text(label)
            .font(.caption2)
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .frame(width: 44)
            .background(color.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - 差异栏

    private var diffColumn: some View {
        VStack(spacing: 0) {
            diffContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// 差异栏状态裁决。占位文案锁定于 spec #42 §4/§5/§7；失败只加内联横幅，不弹 alert。
    @ViewBuilder
    private var diffContent: some View {
        if model.selectedCommit == nil {
            HistoryColumnPlaceholder(message: "选中提交后显示", systemImage: "doc.text")
        } else if model.selectedFile == nil {
            let placeholder = Self.unselectedFileDiffPlaceholder(
                patchResult: model.patchResult,
                isLoadingChangedFiles: model.isLoadingChangedFiles
            )
            HistoryColumnPlaceholder(message: placeholder.message, systemImage: placeholder.systemImage)
        } else if model.isLoadingPatch {
            if let text = model.retainedPatchText {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                InlineDiffView(patchText: text).equatable()
            } else {
                loadingPlaceholder("正在加载差异…")
            }
        } else {
            switch model.patchResult {
            case .content(let text, let isLossyDecoded):
                selectedFileDiff(text, isLossyDecoded: isLossyDecoded)
            case .exceedsLimit:
                HistoryColumnPlaceholder(message: "差异超过 1 MiB 上限，无法显示。", systemImage: "exclamationmark.triangle")
            case .binary:
                HistoryColumnPlaceholder(message: "二进制文件，无文本差异", systemImage: "doc.zipper")
            case .failure(let error, let retainedContent):
                inlineError(error, retry: model.retryPatch)
                if let retainedContent {
                    InlineDiffView(patchText: retainedContent)
                        .equatable()
                }
            case .mergeCommit:
                HistoryColumnPlaceholder(message: "合并提交，不展示差异", systemImage: "arrow.triangle.merge")
            case .emptyCommit:
                HistoryColumnPlaceholder(message: "此提交无文件变更", systemImage: "doc.text")
            case nil:
                HistoryColumnPlaceholder(message: "选中文件后显示", systemImage: "doc.text")
            }
        }
    }

    private func loadingPlaceholder(_ message: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text(message)
                .font(.callout)
                .foregroundStyle(surfaceTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceTheme.primarySurface)
    }

    private func selectedFileDiff(_ patchText: String, isLossyDecoded: Bool) -> some View {
        VStack(spacing: 0) {
            if let file = model.selectedFile {
                columnHeader(displayPath(of: file), patchText: patchText)
            }
            if isLossyDecoded {
                lossyUTF8NoticeBanner
            }
            InlineDiffView(patchText: patchText)
                .equatable()
                .background(surfaceTheme.primarySurface)
        }
    }

    private var lossyUTF8NoticeBanner: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .accessibilityHidden(true)
                Text(Self.lossyUTF8NoticeMessage)
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surfaceTheme.layeredSurface)
            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    private func columnHeader(_ title: String, patchText: String? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(surfaceTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(title)
                if let patchText {
                    Spacer(minLength: 4)
                    CopyPatchButton(text: patchText, usesBrandSkin: surfaceTheme.isBrandSkin, onCopy: copyToPasteboard)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background(surfaceTheme.headerSurface)
            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    private var columnDivider: some View {
        Rectangle()
            .fill(surfaceTheme.divider)
            .frame(width: 1)
            .allowsHitTesting(false)
    }

    // MARK: - 列表选中绑定

    /// 提交列表的 List 选中绑定：读模型当前选中提交；写入 hash 选中对应提交，写入 nil 取消选中。
    /// 点选与方向键导航经同一入口，重复选中不重新加载。
    /// TEST: repo://FolbiTests/GitHistoryViewTests.swift
    static func commitSelectionBinding(model: GitHistoryModel) -> Binding<String?> {
        Binding(
            get: { model.selectedCommit?.hash },
            set: { hash in
                guard hash != model.selectedCommit?.hash else { return }
                model.selectCommit(model.commits.first { $0.hash == hash })
            }
        )
    }

    /// 变更文件列表的 List 选中绑定：写入 path 选中对应文件，写入 nil 清空选中与该文件 patch。
    /// TEST: repo://FolbiTests/GitHistoryViewTests.swift
    static func fileSelectionBinding(model: GitHistoryModel) -> Binding<String?> {
        Binding(
            get: { model.selectedFile?.path },
            set: { path in
                guard path != model.selectedFile?.path else { return }
                model.selectFile(model.changedFiles.first { $0.path == path })
            }
        )
    }

    // MARK: - 内联错误

    /// 栏顶内联错误横幅：图标加一行说明，底部以分隔线与正文分区。
    private func inlineError(_ error: GitError, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(error.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                Spacer()
                Button("重试", action: retry)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surfaceTheme.layeredSurface)
            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    static let lossyUTF8NoticeMessage = "检测到非 UTF-8 字节，已按容错模式显示。"

    static func emptyChangedFilesPlaceholder(for commit: GitCommit?) -> (message: String, systemImage: String) {
        if commit?.isMergeCommit == true {
            return ("合并提交，不展示差异", "arrow.triangle.merge")
        }
        return ("此提交无文件变更", "doc.text")
    }

    static func unselectedFileDiffPlaceholder(
        patchResult: GitPatchResult?,
        isLoadingChangedFiles: Bool
    ) -> (message: String, systemImage: String) {
        if !isLoadingChangedFiles && patchResult == .mergeCommit {
            return ("合并提交，不展示差异", "arrow.triangle.merge")
        }
        if !isLoadingChangedFiles && patchResult == .emptyCommit {
            return ("此提交无文件变更", "doc.text")
        }
        return ("选中文件后显示", "doc.text")
    }

    static func authorDisplayText(for commit: GitCommit) -> String {
        if commit.authorEmail.isEmpty {
            return commit.authorName
        }
        return "\(commit.authorName) <\(commit.authorEmail)>"
    }

    static func commitTooltip(for commit: GitCommit) -> String {
        "\(commit.subject)\n\(authorDisplayText(for: commit))\n\(commit.hash)"
    }

    private func copyCommitHash(_ hash: String) {
        copyToPasteboard(hash)
        copiedCommitHash = hash
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedCommitHash == hash {
                copiedCommitHash = nil
            }
        }
    }

    /// 右键菜单共用的剪贴板写入。只读查看能力，不触碰 .git 或工作区。
    private func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

private struct CopyPatchButton: View {
    let text: String
    let usesBrandSkin: Bool
    let onCopy: (String) -> Void
    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            onCopy(text)
            isCopied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                isCopied = false
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                Text(isCopied ? "已复制" : "复制补丁")
                    .font(.caption)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("复制完整补丁")
        .onChange(of: text) { _ in
            resetTask?.cancel()
            isCopied = false
        }
        .onDisappear {
            resetTask?.cancel()
        }
    }

    private var foregroundColor: Color {
        if isCopied {
            return usesBrandSkin ? BrandPalette.folderGreen : Color(nsColor: .systemGreen)
        }
        return usesBrandSkin ? BrandPalette.primaryText : Color.primary
    }

    private var backgroundColor: Color {
        usesBrandSkin ? BrandPalette.surface : Color(nsColor: .controlBackgroundColor)
    }

    private var borderColor: Color {
        usesBrandSkin ? BrandPalette.divider : Color.secondary.opacity(0.3)
    }
}
