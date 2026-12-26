import AppKit
import SwiftUI

extension Notification.Name {
    static let openQuickOpen = Notification.Name("FolbiOpenQuickOpen")
}

@MainActor
final class QuickOpenSearchState: ObservableObject {
    @Published private(set) var results: [QuickOpenResult] = []
    @Published private(set) var isSearching = false

    private let searchActor: QuickOpenSearchActor
    private var searchTask: Task<[QuickOpenResult]?, Never>?
    private var searchGeneration: UInt64 = 0
    private var resolvedGeneration: UInt64 = 0

    init(searchActor: QuickOpenSearchActor = QuickOpenSearchActor()) {
        self.searchActor = searchActor
    }

    var currentGeneration: UInt64 {
        searchGeneration
    }

    var hasPendingSearch: Bool {
        searchGeneration != resolvedGeneration
    }

    func scheduleSearch(
        query: String,
        files: [IndexedWorkspaceFile],
        recentFileURLs: [URL],
        multiRoot: Bool,
        filesAreSortedByRelativePath: Bool = false,
        limit: Int = 100
    ) {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        searchTask = nil
        isSearching = true

        let actor = searchActor
        searchTask = Task { @MainActor [weak self] in
            let ranked = await actor.rank(
                query: query,
                files: files,
                recentFileURLs: recentFileURLs,
                multiRoot: multiRoot,
                filesAreSortedByRelativePath: filesAreSortedByRelativePath,
                limit: limit
            )
            guard let self, !Task.isCancelled, self.searchGeneration == generation, let ranked else {
                return nil
            }
            self.results = ranked
            self.resolvedGeneration = generation
            self.isSearching = false
            self.searchTask = nil
            return ranked
        }
    }

    func resolveCurrentResults() async -> [QuickOpenResult] {
        let targetGeneration = searchGeneration
        if resolvedGeneration == targetGeneration {
            return results
        }
        if let task = searchTask {
            _ = await task.value
        }
        guard searchGeneration == targetGeneration, resolvedGeneration == targetGeneration else {
            return []
        }
        return results
    }

    func cancelSearch() {
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    func waitForSearchIdle() async {
        _ = await searchTask?.value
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
    @StateObject private var searchState = QuickOpenSearchState()
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var keyMonitor: Any?

    private func recomputeResults() {
        searchState.scheduleSearch(
            query: query,
            files: model.indexedFiles,
            recentFileURLs: model.recentlyOpenedFileURLs,
            multiRoot: model.roots.count > 1,
            filesAreSortedByRelativePath: model.roots.count <= 1,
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

                if searchState.results.isEmpty {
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
                                ForEach(Array(searchState.results.enumerated()), id: \.element.id) { index, result in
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
                        .onChange(of: searchState.results) { _ in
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
                    Text("\(searchState.results.count) / \(model.indexedFiles.count)")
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
            searchState.cancelSearch()
            removeKeyMonitor()
        }
        .onChange(of: query) { _ in
            selectedIndex = 0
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
        guard !searchState.results.isEmpty else { return 0 }
        return min(max(0, selectedIndex), searchState.results.count - 1)
    }

    private func scrollSelectionIntoView(proxy: ScrollViewProxy) {
        guard searchState.results.indices.contains(clampedSelectedIndex) else { return }
        let targetID = searchState.results[clampedSelectedIndex].id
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
        let count = searchState.results.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        let next = (clampedSelectedIndex + delta + count) % count
        selectedIndex = next
    }

    private func openSelectedResult() {
        let requestedSelection = selectedIndex
        Task { @MainActor in
            let requestedGeneration = searchState.currentGeneration
            let latestResults = await searchState.resolveCurrentResults()
            guard searchState.currentGeneration == requestedGeneration, !latestResults.isEmpty else {
                return
            }
            let index = min(max(0, requestedSelection), latestResults.count - 1)
            openResult(latestResults[index])
        }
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
