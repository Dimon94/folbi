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
    @Environment(\.appearanceMode) private var appearanceMode

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                .accessibilityHidden(true)
            Text(message)
                .font(.title3)
                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
    }
}

struct HistoryColumnLoadingPlaceholder: View {
    let message: String
    @Environment(\.appearanceMode) private var appearanceMode

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text(message)
                .font(.title3)
                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
    }
}

private struct HistoryListSelectionBackground: NSViewRepresentable {
    let isSelected: Bool
    let usesBrandSkin: Bool

    func makeNSView(context: Context) -> HistoryListSelectionBackgroundView {
        HistoryListSelectionBackgroundView()
    }

    func updateNSView(_ nsView: HistoryListSelectionBackgroundView, context: Context) {
        nsView.update(isSelected: isSelected, usesBrandSkin: usesBrandSkin)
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

    func update(isSelected: Bool, usesBrandSkin: Bool) {
        self.usesBrandSkin = usesBrandSkin
        layer?.backgroundColor = usesBrandSkin && isSelected
            ? NSColor(BrandPalette.selection).cgColor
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
    @Environment(\.appearanceMode) private var appearanceMode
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
                .overlay(alignment: .trailing) { brandDivider }
            detailArea
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
    }

    private var detailArea: some View {
        VStack(spacing: 0) {
            if let commit = model.selectedCommit {
                commitMetadataBanner(commit)
            }
            HSplitView {
                changedFilesColumn
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 360, maxHeight: .infinity)
                    .overlay(alignment: .trailing) { brandDivider }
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
                        .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.primaryText : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        Text(Self.authorDisplayText(for: commit))
                            .font(.caption)
                            .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.secondary.opacity(0.6))
                            .accessibilityHidden(true)
                        Text(Self.dateFormatter.string(from: commit.authorDate))
                            .font(.caption)
                            .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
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
                        .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(commit.hash)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(
                                    appearanceMode.usesBrandSkin ? BrandPalette.divider : Color(nsColor: .separatorColor),
                                    lineWidth: 1
                                )
                        )
                        .frame(maxWidth: 260, alignment: .trailing)

                    Button {
                        copyCommitHash(commit.hash)
                    } label: {
                        Image(systemName: copiedCommitHash == commit.hash ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12))
                            .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                            .frame(width: 24, height: 24)
                            .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(
                                        appearanceMode.usesBrandSkin ? BrandPalette.divider : Color(nsColor: .separatorColor),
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
            .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color(nsColor: .controlBackgroundColor))

            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)
        }
    }

    // MARK: - 提交列表栏

    private var commitListColumn: some View {
        VStack(spacing: 0) {
            if appearanceMode.usesBrandSkin {
                columnHeader("提交历史")
            }

            if let commitsError = model.commitsError {
                inlineError(commitsError) {
                    model.retryCommits()
                }
            }

            if model.commits.isEmpty && model.isLoadingCommits {
                HistoryColumnLoadingPlaceholder(message: "正在加载提交…")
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
                        HStack(spacing: 6) {
                            Spacer(minLength: 0)
                            ProgressView()
                                .controlSize(.small)
                            Text("正在加载更多…")
                                .font(.caption)
                                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                    } else if model.hasMoreCommits && model.commitsError == nil {
                        LoadMoreAnchor {
                            model.loadNextPage()
                        }
                        .listRowInsets(EdgeInsets())
                        .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("提交列表")
                .scrollContentBackground(appearanceMode.usesBrandSkin ? .hidden : .automatic)
                .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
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
                .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                Text(commit.authorName)
                    .font(.caption)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.dateFormatter.string(from: commit.authorDate))
                    .font(.caption)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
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
                usesBrandSkin: appearanceMode.usesBrandSkin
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
            if appearanceMode.usesBrandSkin {
                columnHeader("已更改文件（\(model.changedFiles.count)）")
            }

            if let changedFilesError = model.changedFilesError {
                inlineError(changedFilesError) {
                    model.retryChangedFiles()
                }
            }

            if model.selectedCommit == nil {
                HistoryColumnPlaceholder(message: "选中提交后显示", systemImage: "doc.text")
            } else if model.isLoadingChangedFiles && model.changedFiles.isEmpty {
                HistoryColumnLoadingPlaceholder(message: "正在加载变更文件…")
            } else if model.changedFiles.isEmpty {
                // diff 执行失败时横幅已承担占位，正文留空；
                // 空输出即合并提交（#44 模型语义，spec #42 §5）。
                if model.changedFilesError == nil {
                    HistoryColumnPlaceholder(message: "合并提交，不展示差异", systemImage: "arrow.triangle.merge")
                }
            } else {
                if model.isLoadingChangedFiles {
                    inlineLoadingBar("正在加载变更文件…")
                }
                List(selection: Self.fileSelectionBinding(model: model)) {
                    ForEach(model.changedFiles, id: \.path) { file in
                        fileRow(file)
                            .tag(file.path)
                    }
                }
                .accessibilityLabel("变更文件")
                .scrollContentBackground(appearanceMode.usesBrandSkin ? .hidden : .automatic)
                .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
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
                usesBrandSkin: appearanceMode.usesBrandSkin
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
            if !model.isLoadingChangedFiles && model.patchResult == .mergeCommit {
                HistoryColumnPlaceholder(message: "合并提交，不展示差异", systemImage: "arrow.triangle.merge")
            } else {
                HistoryColumnPlaceholder(message: "选中文件后显示", systemImage: "doc.text")
            }
        } else if model.isLoadingPatch {
            if let retainedContent = retainedPatchText(from: model.patchResult) {
                inlineLoadingBar("正在加载差异…")
                InlineDiffView(patchText: retainedContent)
                    .equatable()
            } else {
                HistoryColumnLoadingPlaceholder(message: "正在加载差异…")
            }
        } else {
            switch model.patchResult {
            case .content(let text):
                selectedFileDiff(text)
            case .exceedsLimit:
                HistoryColumnPlaceholder(message: "差异超过 1 MiB 上限，无法显示。", systemImage: "exclamationmark.triangle")
            case .binary:
                HistoryColumnPlaceholder(message: "二进制文件，无文本差异", systemImage: "doc.zipper")
            case .failure(let error, let retainedContent):
                inlineError(error) {
                    model.retryPatch()
                }
                if let retainedContent {
                    InlineDiffView(patchText: retainedContent)
                        .equatable()
                }
            case .mergeCommit:
                // 防御分支：合并提交无变更文件可选，正常到不了这里。
                HistoryColumnPlaceholder(message: "合并提交，不展示差异", systemImage: "arrow.triangle.merge")
            case nil:
                HistoryColumnPlaceholder(message: "选中文件后显示", systemImage: "doc.text")
            }
        }
    }

    private func selectedFileDiff(_ patchText: String) -> some View {
        VStack(spacing: 0) {
            if let file = model.selectedFile {
                if appearanceMode.usesBrandSkin {
                    columnHeader(displayPath(of: file))
                } else {
                    Text(displayPath(of: file))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(displayPath(of: file))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
            InlineDiffView(patchText: patchText)
                .equatable()
                .background(appearanceMode.usesBrandSkin ? BrandPalette.surface : Color.clear)
        }
    }

    private func columnHeader(_ title: String) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(title)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color.clear)
            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)
        }
    }

    @ViewBuilder
    private var brandDivider: some View {
        if appearanceMode.usesBrandSkin {
            Rectangle()
                .fill(BrandPalette.divider)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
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
    private func inlineError(_ error: GitError, retryAction: (() -> Void)? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(error.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                Spacer(minLength: 4)
                if let retryAction {
                    Button("重试", action: retryAction)
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.primaryAction : Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color(nsColor: .windowBackgroundColor))
            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)
        }
    }

    private func inlineLoadingBar(_ message: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(appearanceMode.usesBrandSkin ? BrandPalette.secondaryText : Color.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(appearanceMode.usesBrandSkin ? BrandPalette.layeredSurface : Color(nsColor: .windowBackgroundColor))
            Divider()
                .overlay(appearanceMode.usesBrandSkin ? BrandPalette.divider : Color.clear)
        }
    }

    private func retainedPatchText(from result: GitPatchResult?) -> String? {
        switch result {
        case .content(let text):
            return text
        case .failure(_, let retainedContent):
            return retainedContent
        default:
            return nil
        }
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
