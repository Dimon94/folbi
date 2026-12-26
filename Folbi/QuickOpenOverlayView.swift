import AppKit
import SwiftUI

extension Notification.Name {
    static let openQuickOpen = Notification.Name("FolbiOpenQuickOpen")
    static let openGoToLine = Notification.Name("FolbiOpenGoToLine")
}

struct QuickOpenOverlayView: View {
    @ObservedObject var model: WorkspaceModel
    let initialQuery: String
    let hostWindow: NSWindow?
    let onDismiss: () -> Void
    let onFileOpened: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isQueryFocused: Bool
    @State private var query: String
    @State private var selectedIndex = 0
    @State private var keyMonitor: Any?
    @State private var results: [QuickOpenResult] = []
    @State private var parsedQuery: QuickOpenQuery
    @State private var sameFilePreview: DocumentLinePreview?
    @State private var activeDocumentLineCount = 1

    init(
        model: WorkspaceModel,
        initialQuery: String = "",
        hostWindow: NSWindow?,
        onDismiss: @escaping () -> Void,
        onFileOpened: @escaping () -> Void
    ) {
        self.model = model
        self.initialQuery = initialQuery
        self.hostWindow = hostWindow
        self.onDismiss = onDismiss
        self.onFileOpened = onFileOpened
        _query = State(initialValue: initialQuery)
        _parsedQuery = State(initialValue: QuickOpenQuery.parse(initialQuery))
    }

    private func recomputeState() {
        let parsed = QuickOpenQuery.parse(query)
        parsedQuery = parsed
        if parsed.isCurrentFileJump {
            results = []
            if let activeTab = model.activeTab, activeTab.documentURL != nil {
                if let targetLine = parsed.targetLine {
                    let preview = DocumentLinePreview.resolve(
                        in: activeTab.text,
                        requestedLine: targetLine,
                        requestedColumn: parsed.targetColumn
                    )
                    sameFilePreview = preview
                    activeDocumentLineCount = preview.totalLines
                } else {
                    sameFilePreview = nil
                    activeDocumentLineCount = DocumentLinePreview.lineCount(in: activeTab.text)
                }
            } else {
                sameFilePreview = nil
                activeDocumentLineCount = 0
            }
        } else {
            sameFilePreview = nil
            results = QuickOpenMatcher.rank(
                query: query,
                files: model.indexedFiles,
                recentFileURLs: model.recentlyOpenedFileURLs,
                multiRoot: model.roots.count > 1,
                limit: 100
            )
        }
    }

    private var activeDocumentTab: WorkspaceTab? {
        guard let tab = model.activeTab, tab.documentURL != nil else { return nil }
        return tab
    }

    private var footerActionHint: String {
        if parsedQuery.isCurrentFileJump {
            if let preview = sameFilePreview {
                if let column = preview.clampedColumn {
                    return "↩ 跳转到第 \(preview.clampedLine) 行, 第 \(column) 列"
                }
                return "↩ 跳转到第 \(preview.clampedLine) 行"
            }
            return "↩ 跳转"
        }
        if let line = parsedQuery.targetLine {
            if let column = parsedQuery.targetColumn {
                return "↩ 跳转到第 \(line) 行, 第 \(column) 列"
            }
            return "↩ 跳转到第 \(line) 行"
        }
        return "↩ 打开"
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
                .opacity(surfaceTheme.reduceTransparency ? 0.25 : 0.14)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    onDismiss()
                }
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: parsedQuery.isCurrentFileJump ? "arrow.right.to.line" : "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    TextField("快速打开文件，或输入 :行号 跳转…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(surfaceTheme.primaryText)
                        .focused($isQueryFocused)
                        .accessibilityLabel(parsedQuery.isCurrentFileJump ? "转到行输入框" : "快速打开搜索框")

                    if !parsedQuery.isCurrentFileJump && model.isIndexingFiles {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("正在建立文件索引")
                    }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(surfaceTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索词")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                Divider()
                    .overlay(surfaceTheme.divider)

                if parsedQuery.isCurrentFileJump {
                    sameFileJumpBody
                } else if results.isEmpty {
                    VStack(spacing: 6) {
                        Text(model.isIndexingFiles ? "正在索引文件…" : "没有匹配的文件")
                            .font(.callout)
                            .foregroundStyle(surfaceTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                                    QuickOpenRowView(
                                        result: result,
                                        includeRootName: model.roots.count > 1,
                                        positionBadge: parsedQuery.positionBadge,
                                        isSelected: index == clampedSelectedIndex
                                    )
                                    .id(result.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedIndex = index
                                        openResult(result)
                                    }
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 340)
                        .onChange(of: selectedIndex) { _ in
                            scrollSelectionIntoView(proxy: proxy)
                        }
                        .onChange(of: query) { _ in
                            selectedIndex = 0
                            scrollSelectionIntoView(proxy: proxy)
                        }
                    }
                }

                Divider()
                    .overlay(surfaceTheme.divider)

                HStack(spacing: 12) {
                    if !parsedQuery.isCurrentFileJump {
                        Text("↑↓ 选择")
                    }
                    Text(footerActionHint)
                    Text("Esc 关闭")
                    Spacer()
                    if parsedQuery.isCurrentFileJump {
                        if activeDocumentTab != nil {
                            Text("共 \(activeDocumentLineCount) 行")
                                .monospacedDigit()
                        }
                    } else {
                        Text("\(results.count) / \(model.indexedFiles.count)")
                            .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(surfaceTheme.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .frame(width: 560)
            .folbiGlassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.top, 52)
            .padding(.horizontal, 20)
            .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(parsedQuery.isCurrentFileJump ? "转到行" : "快速打开")
        .onAppear {
            recomputeState()
            isQueryFocused = true
            if !initialQuery.isEmpty {
                moveQueryCaretToEnd()
            }
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: query) { _ in
            recomputeState()
        }
        .onChange(of: model.indexedFiles) { _ in
            recomputeState()
        }
        .onChange(of: model.recentlyOpenedFileURLs) { _ in
            recomputeState()
        }
        .onChange(of: model.roots.count) { _ in
            recomputeState()
        }
    }

    @ViewBuilder
    private var sameFileJumpBody: some View {
        if let tab = activeDocumentTab, let documentURL = tab.documentURL {
            if parsedQuery.hasInvalidPositionSuffix {
                VStack(spacing: 6) {
                    Text("无效的行号格式，请输入 :行号 或 :行号:列号")
                        .font(.callout)
                        .foregroundStyle(surfaceTheme.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else if let preview = sameFilePreview {
                VStack(spacing: 2) {
                    QuickOpenJumpRowView(
                        fileURL: documentURL,
                        fileName: tab.displayName,
                        preview: preview
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        jumpInActiveDocument(using: preview)
                    }
                }
                .padding(6)
            } else {
                VStack(spacing: 4) {
                    Text("输入行号（1–\(activeDocumentLineCount)）跳转到 \(tab.displayName)")
                        .font(.callout)
                        .foregroundStyle(surfaceTheme.primaryText)
                    Text("当前位于 \(tab.cursorState.statusText)，支持 :行号 或 :行号:列号")
                        .font(.caption)
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
        } else {
            VStack(spacing: 6) {
                Text("当前没有可跳转的文本文档")
                    .font(.callout)
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }

    private func moveQueryCaretToEnd() {
        DispatchQueue.main.async {
            guard let fieldEditor = (hostWindow ?? NSApp?.keyWindow)?.firstResponder as? NSTextView else { return }
            let end = (fieldEditor.string as NSString).length
            fieldEditor.setSelectedRange(NSRange(location: end, length: 0))
        }
    }

    private var clampedSelectedIndex: Int {
        guard !results.isEmpty else { return 0 }
        return min(max(0, selectedIndex), results.count - 1)
    }

    private func scrollSelectionIntoView(proxy: ScrollViewProxy) {
        guard results.indices.contains(clampedSelectedIndex) else { return }
        let targetID = results[clampedSelectedIndex].id
        if reduceMotion {
            proxy.scrollTo(targetID, anchor: .center)
        } else {
            withAnimation(.easeOut(duration: 0.1)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let hostWindow, event.window !== hostWindow {
                return event
            }
            if let textView = event.window?.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                return event
            }
            switch event.keyCode {
            case 53:
                onDismiss()
                return nil
            case 126:
                if !parsedQuery.isCurrentFileJump {
                    moveSelection(delta: -1)
                }
                return nil
            case 125:
                if !parsedQuery.isCurrentFileJump {
                    moveSelection(delta: 1)
                }
                return nil
            case 36, 76:
                openSelectedResult()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func moveSelection(delta: Int) {
        let count = results.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        let next = (clampedSelectedIndex + delta + count) % count
        selectedIndex = next
    }

    private func openSelectedResult() {
        if parsedQuery.isCurrentFileJump {
            guard let preview = sameFilePreview else { return }
            jumpInActiveDocument(using: preview)
            return
        }
        guard results.indices.contains(clampedSelectedIndex) else { return }
        openResult(results[clampedSelectedIndex])
    }

    private func jumpInActiveDocument(using preview: DocumentLinePreview) {
        if model.navigateActiveDocument(toLine: preview.clampedLine, column: preview.clampedColumn ?? 1) {
            onFileOpened()
            onDismiss()
        }
    }

    private func openResult(_ result: QuickOpenResult) {
        let targetLine = parsedQuery.targetLine
        let targetColumn = parsedQuery.targetColumn ?? 1
        Task { @MainActor in
            let opened: Bool
            if let targetLine {
                opened = await model.openFile(
                    at: result.file.url,
                    targetLine: targetLine,
                    targetColumn: targetColumn
                )
            } else {
                opened = await model.openFile(at: result.file.url)
            }
            if opened {
                onFileOpened()
                onDismiss()
            }
        }
    }
}

private struct QuickOpenJumpRowView: View {
    let fileURL: URL
    let fileName: String
    let preview: DocumentLinePreview

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: FileTreeIcon.symbolName(for: fileURL, isDirectory: false))
                .font(.system(size: 13))
                .foregroundStyle(surfaceTheme.primaryText)
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(fileName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(surfaceTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("共 \(preview.totalLines) 行")
                        .font(.system(size: 11))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .monospacedDigit()
                }

                Text(preview.linePreview.isEmpty ? "（空行）" : preview.linePreview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Text(preview.badgeText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(surfaceTheme.accent)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(surfaceTheme.selection.opacity(surfaceTheme.isBrandSkin ? 1 : 0.28))
        }
        .overlay {
            if surfaceTheme.isHighContrast {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "跳转到 \(fileName) 第 \(preview.clampedLine) 行\(preview.clampedColumn.map { "，第 \($0) 列" } ?? "")，共 \(preview.totalLines) 行"
        )
        .accessibilityAddTraits(.isSelected)
    }
}

private struct QuickOpenRowView: View {
    let result: QuickOpenResult
    let includeRootName: Bool
    let positionBadge: String?
    let isSelected: Bool

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: FileTreeIcon.symbolName(for: result.file.url, isDirectory: false))
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? surfaceTheme.primaryText : surfaceTheme.secondaryText)
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(highlightedText(
                    result.file.fileName,
                    indices: result.matchedFileNameIndices,
                    baseSize: 13,
                    baseColor: surfaceTheme.primaryText
                ))
                .lineLimit(1)
                .truncationMode(.middle)

                Text(highlightedText(
                    result.file.displayPath(includeRootName: includeRootName),
                    indices: result.matchedPathIndices,
                    baseSize: 11,
                    baseColor: surfaceTheme.secondaryText
                ))
                .lineLimit(1)
                .truncationMode(.head)
            }

            Spacer(minLength: 8)

            if let positionBadge {
                Text(positionBadge)
                    .font(.system(size: 11, weight: isSelected ? .medium : .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? surfaceTheme.accent : surfaceTheme.secondaryText)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(surfaceTheme.selection.opacity(surfaceTheme.isBrandSkin ? 1 : 0.28))
            }
        }
        .overlay {
            if isSelected && surfaceTheme.isHighContrast {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(result.file.fileName)，\(result.file.displayPath(includeRootName: includeRootName))\(positionBadge.map { "，跳转位置 \($0)" } ?? "")"
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func highlightedText(
        _ string: String,
        indices: [Int],
        baseSize: CGFloat,
        baseColor: Color
    ) -> AttributedString {
        guard !indices.isEmpty else {
            var plain = AttributedString(string)
            plain.font = .system(size: baseSize)
            plain.foregroundColor = baseColor
            return plain
        }
        let matchSet = Set(indices)
        var attributed = AttributedString()
        for (index, character) in Array(string).enumerated() {
            var segment = AttributedString(String(character))
            if matchSet.contains(index) {
                segment.font = .system(size: baseSize, weight: .semibold)
                segment.foregroundColor = surfaceTheme.accent
            } else {
                segment.font = .system(size: baseSize)
                segment.foregroundColor = baseColor
            }
            attributed.append(segment)
        }
        return attributed
    }
}
