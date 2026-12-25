import AppKit
import SwiftUI

extension Notification.Name {
    static let openQuickOpen = Notification.Name("FolbiOpenQuickOpen")
}

@MainActor
final class QuickOpenState: ObservableObject {
    typealias Ranker = @Sendable (String, [IndexedWorkspaceFile], [URL], Bool, Int) async -> [QuickOpenResult]

    @Published private(set) var results: [QuickOpenResult] = []
    @Published private(set) var isRanking = false

    private let ranker: Ranker
    private var rankingTask: Task<Void, Never>?
    private var rankingGeneration: UInt64 = 0

    init(
        ranker: @escaping Ranker = { query, files, recentFileURLs, multiRoot, limit in
            QuickOpenMatcher.rank(
                query: query,
                files: files,
                recentFileURLs: recentFileURLs,
                multiRoot: multiRoot,
                limit: limit
            )
        }
    ) {
        self.ranker = ranker
    }

    func scheduleRanking(
        query: String,
        files: [IndexedWorkspaceFile],
        recentFileURLs: [URL],
        multiRoot: Bool,
        limit: Int = 100
    ) {
        rankingGeneration &+= 1
        let generation = rankingGeneration
        rankingTask?.cancel()
        isRanking = true

        let activeRanker = ranker
        rankingTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let ranked = await activeRanker(query, files, recentFileURLs, multiRoot, limit)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.rankingGeneration == generation else { return }
                self.results = ranked
                self.isRanking = false
                self.rankingTask = nil
            }
        }
    }

    func cancelRanking() {
        rankingGeneration &+= 1
        rankingTask?.cancel()
        rankingTask = nil
        isRanking = false
    }

    func waitForRankingIdle() async {
        await rankingTask?.value
    }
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
    @StateObject private var state = QuickOpenState()

    private func recomputeResults() {
        state.scheduleRanking(
            query: query,
            files: model.indexedFiles,
            recentFileURLs: model.recentlyOpenedFileURLs,
            multiRoot: model.roots.count > 1,
            limit: 100
        )
    }

    private var indexCountLabel: String {
        let countText = model.isFileIndexCapped
            ? "\(model.indexedFiles.count)+"
            : "\(model.indexedFiles.count)"
        return "\(state.results.count) / \(countText)"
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

                    if model.isIndexingFiles || state.isRanking {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(model.isIndexingFiles ? "正在建立文件索引" : "正在匹配文件")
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

                if state.results.isEmpty {
                    VStack(spacing: 6) {
                        Text(model.isIndexingFiles || state.isRanking ? "正在索引文件…" : "没有匹配的文件")
                            .font(.callout)
                            .foregroundStyle(surfaceTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(state.results.enumerated()), id: \.element.id) { index, result in
                                    QuickOpenRowView(
                                        result: result,
                                        includeRootName: model.roots.count > 1,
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
                    Text("↑↓ 选择")
                    Text("↩ 打开")
                    Text("Esc 关闭")
                    Spacer()
                    Toggle("包含被忽略文件", isOn: $model.includeIgnoredFiles)
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                        .accessibilityLabel("包含被忽略文件")
                    Text(indexCountLabel)
                        .help(model.isFileIndexCapped ? "文件索引已达上限" : "")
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
        .accessibilityLabel("快速打开")
        .onAppear {
            recomputeResults()
            isQueryFocused = true
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
            state.cancelRanking()
        }
        .onChange(of: query) { _ in
            recomputeResults()
        }
        .onChange(of: model.fileIndexStructureRevision) { _ in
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
        guard !state.results.isEmpty else { return 0 }
        return min(max(0, selectedIndex), state.results.count - 1)
    }

    private func scrollSelectionIntoView(proxy: ScrollViewProxy) {
        guard state.results.indices.contains(clampedSelectedIndex) else { return }
        let targetID = state.results[clampedSelectedIndex].id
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
        let count = state.results.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        let next = (clampedSelectedIndex + delta + count) % count
        selectedIndex = next
    }

    private func openSelectedResult() {
        guard state.results.indices.contains(clampedSelectedIndex) else { return }
        openResult(state.results[clampedSelectedIndex])
    }

    private func openResult(_ result: QuickOpenResult) {
        Task { @MainActor in
            let opened = await model.openFile(at: result.file.url)
            if opened {
                onFileOpened()
                onDismiss()
            }
        }
    }
}

private struct QuickOpenRowView: View {
    let result: QuickOpenResult
    let includeRootName: Bool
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

            Spacer(minLength: 0)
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
        .accessibilityLabel("\(result.file.fileName)，\(result.file.displayPath(includeRootName: includeRootName))")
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
