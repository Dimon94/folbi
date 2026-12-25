import SwiftUI

struct DocumentStatusBarLayoutPolicy: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case singleRow
        case twoTier
    }

    static let twoTierWidthThreshold: CGFloat = 520
    static let singleRowHeight: CGFloat = 26

    let mode: Mode

    static func resolve(width: CGFloat, hasAlert: Bool) -> DocumentStatusBarLayoutPolicy {
        guard hasAlert else {
            return DocumentStatusBarLayoutPolicy(mode: .singleRow)
        }
        let mode: Mode = width < twoTierWidthThreshold ? .twoTier : .singleRow
        return DocumentStatusBarLayoutPolicy(mode: mode)
    }

    var isTwoTier: Bool {
        mode == .twoTier
    }
}

enum DocumentStatusBarPathFormatter {
    static func displayPath(for documentURL: URL, rootURL: URL?) -> String {
        let standardizedDocument = documentURL.standardizedFileURL
        if let rootURL {
            let rootComponents = rootURL.standardizedFileURL.pathComponents
            let documentComponents = standardizedDocument.pathComponents
            if documentComponents.starts(with: rootComponents),
               documentComponents.count > rootComponents.count {
                return documentComponents.dropFirst(rootComponents.count).joined(separator: "/")
            }
        }
        return documentURL.isFileURL ? standardizedDocument.path : documentURL.path
    }
}

enum DocumentStatusBarAccessibility {
    static let containerLabel = "文档状态栏"
    static let unreadablePopoverLabel = "磁盘文件无法读取"
    static let unreadablePopoverHint = "查看磁盘文件无法读取的原因"
    static let saveErrorPopoverLabel = "自动保存失败"
    static let saveErrorPopoverHint = "查看自动保存失败原因"
    static let overwriteDiskHint = "用当前编辑器内容覆盖磁盘上的文件"
    static let reloadFromDiskHint = "丢弃未保存修改并从磁盘重新载入文件"
    static let recreateFileHint = "在原路径重新创建文件并写入当前内容"
    static let closeFileHint = "关闭当前标签页"
    static let retrySaveHint = "重新尝试保存当前文件"
}

private struct StatusBarWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

struct DocumentStatusBar: View {
    private enum AlertKind: Equatable {
        case modifiedOnDisk
        case deletedOrMoved(isDirty: Bool)
        case unreadableOnDisk(reason: String)
        case automaticSaveError(message: String)
    }

    @ObservedObject var model: WorkspaceModel
    @ObservedObject var tab: WorkspaceTab
    let documentURL: URL
    var overrideWidth: CGFloat? = nil

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isShowingSaveErrorPopover = false
    @State private var isShowingUnreadablePopover = false
    @State private var measuredWidth: CGFloat = DocumentStatusBarLayoutPolicy.twoTierWidthThreshold

    private var activeAlert: AlertKind? {
        switch tab.externalDocumentState {
        case .modifiedOnDisk:
            return .modifiedOnDisk
        case .deletedOrMoved:
            return .deletedOrMoved(isDirty: tab.isDirty)
        case .unreadableOnDisk(let reason):
            return .unreadableOnDisk(reason: reason)
        case .synced:
            if let error = tab.automaticSaveError {
                return .automaticSaveError(message: error)
            }
            return nil
        }
    }

    private var effectiveWidth: CGFloat {
        overrideWidth ?? measuredWidth
    }

    private var layoutPolicy: DocumentStatusBarLayoutPolicy {
        DocumentStatusBarLayoutPolicy.resolve(width: effectiveWidth, hasAlert: activeAlert != nil)
    }

    private var displayPath: String {
        DocumentStatusBarPathFormatter.displayPath(
            for: documentURL,
            rootURL: model.root(containing: documentURL)?.url
        )
    }

    var body: some View {
        Group {
            if let alert = activeAlert, layoutPolicy.isTwoTier {
                twoTierContent(alert: alert)
            } else {
                singleRowContent
            }
        }
        .font(.caption)
        .frame(
            maxWidth: .infinity,
            minHeight: DocumentStatusBarLayoutPolicy.singleRowHeight,
            alignment: .leading
        )
        .background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: StatusBarWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
        .overlay(alignment: .top) {
            if activeAlert != nil {
                Rectangle()
                    .fill(surfaceTheme.warningBorder)
                    .frame(height: 1)
            }
        }
        .folbiTabStripSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(DocumentStatusBarAccessibility.containerLabel)
        .onPreferenceChange(StatusBarWidthPreferenceKey.self) { width in
            if width > 0, abs(measuredWidth - width) > 0.5 {
                measuredWidth = width
            }
        }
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

    private var singleRowContent: some View {
        HStack(spacing: 8) {
            pathText
            Spacer(minLength: 8)
            if tab.documentEditorKind == .plainText {
                plainTextBadge
            }
            if let alert = activeAlert {
                HStack(spacing: 6) {
                    warningIndicator(for: alert)
                    alertActions(for: alert)
                }
            } else if tab.isDirty {
                Text("未保存")
                    .lineLimit(1)
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
        }
        .padding(.horizontal, 10)
    }

    private func twoTierContent(alert: AlertKind) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                pathText
                    .layoutPriority(0)
                Spacer(minLength: 4)
                warningIndicator(for: alert)
                    .layoutPriority(1)
            }
            HStack(spacing: 6) {
                if tab.documentEditorKind == .plainText {
                    plainTextBadge
                }
                Spacer(minLength: 4)
                alertActions(for: alert)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var pathText: some View {
        Text(displayPath)
            .foregroundStyle(surfaceTheme.secondaryText)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(documentURL.path)
    }

    private var plainTextBadge: some View {
        Text("纯文本（长行）")
            .lineLimit(1)
            .foregroundStyle(surfaceTheme.secondaryText)
    }

    @ViewBuilder
    private func warningIndicator(for alert: AlertKind) -> some View {
        switch alert {
        case .modifiedOnDisk:
            Label("磁盘内容已变化", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(surfaceTheme.warningForeground)
                .fixedSize(horizontal: false, vertical: true)
        case .deletedOrMoved(let isDirty):
            Label(
                isDirty ? "文件已被外部删除或移动（有未保存修改）" : "文件已被外部删除或移动",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(surfaceTheme.warningForeground)
            .fixedSize(horizontal: false, vertical: true)
        case .unreadableOnDisk(let reason):
            Button {
                isShowingUnreadablePopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("磁盘文件无法读取")
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "info.circle")
                }
                .foregroundStyle(surfaceTheme.warningForeground)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(surfaceTheme.warningBackground)
                )
            }
            .buttonStyle(.plain)
            .help(DocumentStatusBarAccessibility.unreadablePopoverHint)
            .accessibilityLabel(DocumentStatusBarAccessibility.unreadablePopoverLabel)
            .accessibilityHint(DocumentStatusBarAccessibility.unreadablePopoverHint)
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
                .environment(\.surfaceTheme, surfaceTheme)
            }
        case .automaticSaveError(let error):
            Button {
                isShowingSaveErrorPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("自动保存失败")
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "info.circle")
                }
                .foregroundStyle(surfaceTheme.warningForeground)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(surfaceTheme.warningBackground)
                )
            }
            .buttonStyle(.plain)
            .help(DocumentStatusBarAccessibility.saveErrorPopoverHint)
            .accessibilityLabel(DocumentStatusBarAccessibility.saveErrorPopoverLabel)
            .accessibilityHint(DocumentStatusBarAccessibility.saveErrorPopoverHint)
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
                .environment(\.surfaceTheme, surfaceTheme)
            }
        }
    }

    @ViewBuilder
    private func alertActions(for alert: AlertKind) -> some View {
        switch alert {
        case .modifiedOnDisk:
            InlineActionButton(
                title: "覆盖磁盘",
                style: .primary,
                accessibilityHint: DocumentStatusBarAccessibility.overwriteDiskHint
            ) {
                Task {
                    _ = await model.overwriteDiskFromBuffer(tab: tab)
                }
            }
            InlineActionButton(
                title: "重新载入",
                style: .secondary,
                accessibilityHint: DocumentStatusBarAccessibility.reloadFromDiskHint
            ) {
                Task {
                    _ = await model.reloadFromDisk(tab: tab)
                }
            }
        case .deletedOrMoved:
            InlineActionButton(
                title: "重新创建文件",
                style: .primary,
                accessibilityHint: DocumentStatusBarAccessibility.recreateFileHint
            ) {
                Task {
                    _ = await model.overwriteDiskFromBuffer(tab: tab)
                }
            }
            InlineActionButton(
                title: "关闭文件",
                style: .secondary,
                accessibilityHint: DocumentStatusBarAccessibility.closeFileHint
            ) {
                Task {
                    _ = await model.closeTab(id: tab.id)
                }
            }
        case .unreadableOnDisk:
            InlineActionButton(
                title: "覆盖磁盘",
                style: .primary,
                accessibilityHint: DocumentStatusBarAccessibility.overwriteDiskHint
            ) {
                isShowingUnreadablePopover = false
                Task {
                    _ = await model.overwriteDiskFromBuffer(tab: tab)
                }
            }
            InlineActionButton(
                title: "关闭文件",
                style: .secondary,
                accessibilityHint: DocumentStatusBarAccessibility.closeFileHint
            ) {
                isShowingUnreadablePopover = false
                Task {
                    _ = await model.closeTab(id: tab.id)
                }
            }
        case .automaticSaveError:
            InlineActionButton(
                title: "重试保存",
                style: .primary,
                accessibilityHint: DocumentStatusBarAccessibility.retrySaveHint
            ) {
                isShowingSaveErrorPopover = false
                Task {
                    _ = await model.save(tab: tab)
                }
            }
        }
    }
}
