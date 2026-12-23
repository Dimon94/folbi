import AppKit
import SwiftUI

extension Notification.Name {
    static let openQuickOpen = Notification.Name("FolbiOpenQuickOpen")
}

struct QuickOpenOverlayView: View {
    @ObservedObject var model: WorkspaceModel
    let hostWindow: NSWindow?
    let onDismiss: () -> Void
    let onFileOpened: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isQueryFocused: Bool
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var keyMonitor: Any?
    @State private var results: [QuickOpenResult] = []
    @State private var openErrorMessage: String?

    private func recomputeResults() {
        results = QuickOpenMatcher.rank(
            query: query,
            files: model.indexedFiles,
            recentFileURLs: model.recentlyOpenedFileURLs,
            multiRoot: model.roots.count > 1,
            limit: 100
        )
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
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    TextField("快速打开文件…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(surfaceTheme.primaryText)
                        .focused($isQueryFocused)
                        .accessibilityLabel("快速打开搜索框")

                    if model.isIndexingFiles {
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

                if let openErrorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)

                        Text(openErrorMessage)
                            .font(.caption)
                            .foregroundStyle(surfaceTheme.discovery.errorBannerText)
                            .lineLimit(2)

                        Spacer(minLength: 4)

                        Button {
                            self.openErrorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(surfaceTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭错误提示")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(surfaceTheme.discovery.errorBannerFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(surfaceTheme.discovery.errorBannerBorder, lineWidth: 1)
                    )
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                    .accessibilityElement(children: .combine)
                }

                if results.isEmpty {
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
                                        isSelected: index == clampedSelectedIndex,
                                        onActivate: {
                                            selectedIndex = index
                                            openResult(result)
                                        }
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
                            openErrorMessage = nil
                            scrollSelectionIntoView(proxy: proxy)
                        }
                        .onChange(of: query) { _ in
                            openErrorMessage = nil
                            selectedIndex = 0
                            scrollSelectionIntoView(proxy: proxy)
                        }
                    }
                }

                Divider()
                    .overlay(surfaceTheme.divider)

                HStack(spacing: 12) {
                    Text("↑↓ 选择")
                    Text("↩ 打开")
                    Text("Esc 关闭")
                    Spacer()
                    Text("\(results.count) / \(model.indexedFiles.count)")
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
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: openErrorMessage)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("快速打开")
        .onAppear {
            recomputeResults()
            isQueryFocused = true
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: query) { _ in
            openErrorMessage = nil
            recomputeResults()
        }
        .onChange(of: model.indexedFiles) { _ in
            recomputeResults()
        }
        .onChange(of: model.recentlyOpenedFileURLs) { _ in
            recomputeResults()
        }
        .onChange(of: model.roots.count) { _ in
            recomputeResults()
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
                moveSelection(delta: -1)
                return nil
            case 125:
                moveSelection(delta: 1)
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
        guard results.indices.contains(clampedSelectedIndex) else { return }
        openResult(results[clampedSelectedIndex])
    }

    private func openResult(_ result: QuickOpenResult) {
        openErrorMessage = nil
        Task { @MainActor in
            let opened = await model.openFile(at: result.file.url, presentsError: false)
            if opened {
                onFileOpened()
                onDismiss()
            } else {
                openErrorMessage = "无法打开“\(result.file.fileName)”，请检查文件是否存在或具有读取权限。"
            }
        }
    }
}

private struct QuickOpenRowView: View {
    let result: QuickOpenResult
    let includeRootName: Bool
    let isSelected: Bool
    let onActivate: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovered = false

    var body: some View {
        let discovery = surfaceTheme.discovery
        HStack(spacing: 8) {
            Image(systemName: FileTreeIcon.symbolName(for: result.file.url, isDirectory: false))
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? discovery.selectedRowPrimaryText : surfaceTheme.secondaryText)
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(highlightedText(
                    result.file.fileName,
                    indices: result.matchedFileNameIndices,
                    baseSize: 13,
                    baseColor: isSelected ? discovery.selectedRowPrimaryText : surfaceTheme.primaryText,
                    matchedColor: isSelected ? discovery.selectedMatchedText : discovery.matchedText
                ))
                .lineLimit(1)
                .truncationMode(.middle)

                Text(highlightedText(
                    result.file.displayPath(includeRootName: includeRootName),
                    indices: result.matchedPathIndices,
                    baseSize: 11,
                    baseColor: isSelected ? discovery.selectedRowSecondaryText : surfaceTheme.secondaryText,
                    matchedColor: isSelected ? discovery.selectedMatchedText : discovery.matchedText
                ))
                .lineLimit(1)
                .truncationMode(.head)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(discovery.selectedRowFill)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(discovery.rowHoverFill)
            }
        }
        .overlay {
            if isSelected && (surfaceTheme.isHighContrast || surfaceTheme.isBrandSkin) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(discovery.selectedRowBorder, lineWidth: 1)
            }
        }
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(result.file.fileName)，\(result.file.displayPath(includeRootName: includeRootName))")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            onActivate()
        }
    }

    private func highlightedText(
        _ string: String,
        indices: [Int],
        baseSize: CGFloat,
        baseColor: Color,
        matchedColor: Color
    ) -> AttributedString {
        guard !indices.isEmpty else {
            var plain = AttributedString(string)
            plain.font = .system(size: baseSize)
            plain.foregroundColor = baseColor
            return plain
        }
        let matchSet = Set(indices)
        let shouldUnderline = isSelected || surfaceTheme.isHighContrast
        var attributed = AttributedString()
        for (index, character) in Array(string).enumerated() {
            var segment = AttributedString(String(character))
            if matchSet.contains(index) {
                segment.font = .system(size: baseSize, weight: .semibold)
                segment.foregroundColor = matchedColor
                if shouldUnderline {
                    segment[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
                }
            } else {
                segment.font = .system(size: baseSize)
                segment.foregroundColor = baseColor
            }
            attributed.append(segment)
        }
        return attributed
    }
}
