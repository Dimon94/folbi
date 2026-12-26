import AppKit
import SwiftUI

extension Notification.Name {
    static let focusProjectSearch = Notification.Name("FolbiFocusProjectSearch")
}

enum ProjectSearchNavigationItem: Equatable, Hashable, Identifiable {
    case fileGroup(URL)
    case match(ProjectSearchLineMatch)

    var id: String {
        switch self {
        case .fileGroup(let url):
            return "group:\(url.absoluteString)"
        case .match(let match):
            return "match:\(match.id)"
        }
    }
}

enum ProjectSearchEmptyState: Equatable {
    case indexing
    case filteredEmpty(activeFilterCount: Int, filtersHidden: Bool)
    case noMatches

    static func resolve(
        isIndexingFiles: Bool,
        activeFilterCount: Int,
        showsFilterFields: Bool
    ) -> ProjectSearchEmptyState {
        if isIndexingFiles {
            return .indexing
        }
        if activeFilterCount > 0 {
            return .filteredEmpty(
                activeFilterCount: activeFilterCount,
                filtersHidden: !showsFilterFields
            )
        }
        return .noMatches
    }
}

enum ProjectSearchKeyboardNavigator {
    static func visibleItems(
        groups: [ProjectSearchFileGroup],
        collapsedFileURLs: Set<URL>
    ) -> [ProjectSearchNavigationItem] {
        var items: [ProjectSearchNavigationItem] = []
        for group in groups {
            items.append(.fileGroup(group.file.url))
            if !collapsedFileURLs.contains(group.file.url) {
                for match in group.matches {
                    items.append(.match(match))
                }
            }
        }
        return items
    }

    static func moveSelection(
        current: ProjectSearchNavigationItem?,
        delta: Int,
        items: [ProjectSearchNavigationItem]
    ) -> ProjectSearchNavigationItem? {
        guard !items.isEmpty else { return nil }
        guard let current, let index = items.firstIndex(of: current) else {
            return delta >= 0 ? items.first : items.last
        }
        let nextIndex = min(max(0, index + delta), items.count - 1)
        return items[nextIndex]
    }

    static func handleLeftArrow(
        current: ProjectSearchNavigationItem?,
        collapsedFileURLs: Set<URL>
    ) -> (selected: ProjectSearchNavigationItem?, collapsedFileURLs: Set<URL>) {
        guard let current else { return (nil, collapsedFileURLs) }
        var updatedCollapsed = collapsedFileURLs
        switch current {
        case .fileGroup(let url):
            updatedCollapsed.insert(url)
            return (.fileGroup(url), updatedCollapsed)
        case .match(let match):
            return (.fileGroup(match.fileURL), updatedCollapsed)
        }
    }

    static func handleRightArrow(
        current: ProjectSearchNavigationItem?,
        groups: [ProjectSearchFileGroup],
        collapsedFileURLs: Set<URL>
    ) -> (selected: ProjectSearchNavigationItem?, collapsedFileURLs: Set<URL>) {
        guard let current else { return (nil, collapsedFileURLs) }
        var updatedCollapsed = collapsedFileURLs
        switch current {
        case .fileGroup(let url):
            if updatedCollapsed.contains(url) {
                updatedCollapsed.remove(url)
                return (.fileGroup(url), updatedCollapsed)
            }
            if let group = groups.first(where: { $0.file.url == url }),
               let firstMatch = group.matches.first {
                return (.match(firstMatch), updatedCollapsed)
            }
            return (.fileGroup(url), updatedCollapsed)
        case .match:
            return (current, updatedCollapsed)
        }
    }
}

@MainActor
final class ProjectSearchState: ObservableObject {
    @Published var queryText = ""
    @Published var isCaseSensitive = false
    @Published var isWholeWord = false
    @Published var isRegularExpression = false
    @Published var includeGlob = ""
    @Published var excludeGlob = ""

    @Published private(set) var groups: [ProjectSearchFileGroup] = []
    @Published private(set) var isSearching = false
    @Published private(set) var totalMatches = 0
    @Published private(set) var searchedFileCount = 0
    @Published private(set) var isTruncated = false
    @Published private(set) var regexError: String?

    let maxMatches: Int
    private let searchActor: ProjectSearchActor
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0

    init(
        searchActor: ProjectSearchActor = ProjectSearchActor(),
        maxMatches: Int = 5_000
    ) {
        self.searchActor = searchActor
        self.maxMatches = maxMatches
    }

    var currentQuery: ProjectSearchQuery {
        ProjectSearchQuery(
            text: queryText,
            isCaseSensitive: isCaseSensitive,
            isWholeWord: isWholeWord,
            isRegularExpression: isRegularExpression,
            includeGlob: includeGlob,
            excludeGlob: excludeGlob,
            maxMatches: maxMatches
        )
    }

    func runSearch(
        files: [IndexedWorkspaceFile],
        debounce: Duration? = .milliseconds(120)
    ) {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        searchTask = nil

        let query = currentQuery
        guard !query.text.isEmpty else {
            groups = []
            isSearching = false
            totalMatches = 0
            searchedFileCount = 0
            isTruncated = false
            regexError = nil
            return
        }

        groups = []
        totalMatches = 0
        searchedFileCount = 0
        isTruncated = false
        regexError = nil
        isSearching = true

        let actor = searchActor
        searchTask = Task { @MainActor [weak self] in
            if let debounce {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }

            let stream = await actor.search(query: query, files: files)
            for await event in stream {
                guard !Task.isCancelled, self.searchGeneration == generation else {
                    return
                }
                switch event {
                case .fileMatches(let group):
                    self.groups.append(group)
                    self.totalMatches += group.matches.count
                case .completed(let total, let searched, let truncated):
                    self.totalMatches = total
                    self.searchedFileCount = searched
                    self.isTruncated = truncated
                    self.isSearching = false
                case .invalidRegularExpression(let message):
                    self.regexError = message
                    self.isSearching = false
                }
            }

            if self.searchGeneration == generation {
                self.isSearching = false
                self.searchTask = nil
            }
        }
    }

    func cancelSearch() {
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    func clearResults() {
        cancelSearch()
        groups = []
        totalMatches = 0
        searchedFileCount = 0
        isTruncated = false
        regexError = nil
    }

    func waitForSearchIdle() async {
        await searchTask?.value
    }
}

struct ProjectSearchSidebarView: View {
    private enum SearchFocusField: Hashable {
        case query
        case results
    }

    @ObservedObject var model: WorkspaceModel
    @ObservedObject var searchState: ProjectSearchState
    let focusTrigger: Int
    let hostWindow: NSWindow?
    let isKeyboardNavigationEnabled: Bool
    let onSelectMatch: (ProjectSearchLineMatch) -> Void

    init(
        model: WorkspaceModel,
        searchState: ProjectSearchState,
        focusTrigger: Int,
        hostWindow: NSWindow? = nil,
        isKeyboardNavigationEnabled: Bool = true,
        onSelectMatch: @escaping (ProjectSearchLineMatch) -> Void
    ) {
        self.model = model
        self.searchState = searchState
        self.focusTrigger = focusTrigger
        self.hostWindow = hostWindow
        self.isKeyboardNavigationEnabled = isKeyboardNavigationEnabled
        self.onSelectMatch = onSelectMatch
    }

    @Environment(\.surfaceTheme) private var surfaceTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedField: SearchFocusField?
    @State private var showsFilterFields = false
    @State private var collapsedFileURLs: Set<URL> = []
    @State private var selectedItem: ProjectSearchNavigationItem?
    @State private var keyMonitor: Any?
    @State private var isFilterButtonHovered = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    TextField("在文件夹中查找…", text: $searchState.queryText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(surfaceTheme.primaryText)
                        .focused($focusedField, equals: .query)
                        .accessibilityLabel("项目搜索关键词")

                    if !searchState.queryText.isEmpty {
                        Button {
                            searchState.queryText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(surfaceTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : surfaceTheme.layeredSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
                )

                HStack(spacing: 4) {
                    SearchOptionToggle(
                        label: "Aa",
                        helpText: "区分大小写",
                        isOn: $searchState.isCaseSensitive
                    )
                    SearchOptionToggle(
                        label: "W",
                        helpText: "全词匹配",
                        isOn: $searchState.isWholeWord
                    )
                    SearchOptionToggle(
                        label: ".*",
                        helpText: "正则表达式",
                        isOn: $searchState.isRegularExpression
                    )

                    Spacer(minLength: 4)

                    filterToggleButton
                }

                if showsFilterFields {
                    VStack(spacing: 5) {
                        SearchFilterField(
                            placeholder: "包含文件，如 *.swift, Sources/**",
                            text: $searchState.includeGlob,
                            accessibilityLabel: "包含文件 glob"
                        )
                        SearchFilterField(
                            placeholder: "排除文件，如 *.json, Tests/**",
                            text: $searchState.excludeGlob,
                            accessibilityLabel: "排除文件 glob"
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()
                .overlay(surfaceTheme.divider)

            statusHeader

            if let regexError = searchState.regexError {
                VStack(alignment: .leading, spacing: 4) {
                    Label("正则表达式无效", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    Text(regexError)
                        .font(.caption2)
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            } else if searchState.queryText.isEmpty {
                Text("输入关键词跨文件夹搜索")
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if searchState.groups.isEmpty && !searchState.isSearching {
                emptyResultsView
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(searchState.groups) { group in
                                SearchFileGroupView(
                                    group: group,
                                    includeRootName: model.roots.count > 1,
                                    isCollapsed: collapsedFileURLs.contains(group.file.url),
                                    selectedItem: selectedItem,
                                    onToggleCollapse: {
                                        selectedItem = .fileGroup(group.file.url)
                                        focusedField = .results
                                        toggleGroupCollapse(for: group.file.url)
                                    },
                                    onSelectMatch: { match in
                                        selectedItem = .match(match)
                                        onSelectMatch(match)
                                    }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .focusable()
                    .focused($focusedField, equals: .results)
                    .onChange(of: selectedItem) { target in
                        guard let target else { return }
                        if reduceMotion {
                            proxy.scrollTo(target.id, anchor: .center)
                        } else {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(target.id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            focusQueryField()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: focusTrigger) { _ in
            focusQueryField()
        }
        .onChange(of: searchState.queryText) { _ in triggerSearch() }
        .onChange(of: searchState.isCaseSensitive) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.isWholeWord) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.isRegularExpression) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.includeGlob) { _ in triggerSearch() }
        .onChange(of: searchState.excludeGlob) { _ in triggerSearch() }
        .onChange(of: searchState.groups) { _ in
            reconcileSelectedItem()
        }
        .onChange(of: model.indexedFiles) { _ in
            if !searchState.queryText.isEmpty {
                triggerSearch(debounce: .milliseconds(80))
            }
        }
    }

    private var activeGlobFilterCount: Int {
        let includeActive = !searchState.includeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let excludeActive = !searchState.excludeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (includeActive ? 1 : 0) + (excludeActive ? 1 : 0)
    }

    private var hasActiveGlobs: Bool {
        activeGlobFilterCount > 0
    }

    private var filterToggleButton: some View {
        let isActive = showsFilterFields || hasActiveGlobs
        let discovery = surfaceTheme.discovery
        return Button {
            showsFilterFields.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? discovery.activeToggleForeground : discovery.inactiveToggleForeground)
                    .accessibilityHidden(true)

                if activeGlobFilterCount > 0 {
                    Text("\(activeGlobFilterCount)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(discovery.selectedRowPrimaryText)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(discovery.selectedRowFill)
                        )
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        isActive
                            ? discovery.activeToggleFill
                            : (isFilterButtonHovered ? discovery.rowHoverFill : discovery.inactiveToggleFill)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        isActive ? discovery.activeToggleBorder : discovery.inactiveToggleBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isFilterButtonHovered = $0 }
        .help("包含/排除文件过滤")
        .accessibilityLabel(showsFilterFields ? "折叠文件过滤" : "展开文件过滤")
        .accessibilityValue(activeGlobFilterCount > 0 ? "已启用 \(activeGlobFilterCount) 项过滤" : "未启用过滤")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    @ViewBuilder
    private var emptyResultsView: some View {
        let state = ProjectSearchEmptyState.resolve(
            isIndexingFiles: model.isIndexingFiles,
            activeFilterCount: activeGlobFilterCount,
            showsFilterFields: showsFilterFields
        )
        switch state {
        case .indexing:
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在建立文件索引…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(surfaceTheme.primaryText)
                Text("索引完成后将自动更新搜索结果")
                    .font(.caption2)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .filteredEmpty(let count, let filtersHidden):
            VStack(spacing: 8) {
                Text("没有找到匹配结果")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(surfaceTheme.primaryText)
                Text(filtersHidden ? "已启用 \(count) 项隐藏的文件过滤条件" : "当前文件过滤条件可能排除了匹配文件")
                    .font(.caption2)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("清除文件过滤") {
                    searchState.includeGlob = ""
                    searchState.excludeGlob = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .noMatches:
            Text("没有找到匹配结果")
                .font(.caption)
                .foregroundStyle(surfaceTheme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var statusHeader: some View {
        if !searchState.queryText.isEmpty {
            HStack(spacing: 6) {
                if searchState.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                    Text("已找到 \(searchState.totalMatches) 处匹配…")
                } else {
                    Text("\(searchState.groups.count) 个文件，\(searchState.totalMatches) 处匹配")
                }
                Spacer(minLength: 4)
                if searchState.isTruncated {
                    Text("已达 \(searchState.maxMatches) 条上限")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption2)
            .foregroundStyle(surfaceTheme.secondaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    private func focusQueryField() {
        focusedField = .query
        DispatchQueue.main.async {
            focusedField = .query
        }
    }

    private func toggleGroupCollapse(for url: URL) {
        if collapsedFileURLs.contains(url) {
            collapsedFileURLs.remove(url)
        } else {
            collapsedFileURLs.insert(url)
            if case .match(let match) = selectedItem, match.fileURL == url {
                selectedItem = .fileGroup(url)
            }
        }
    }

    private func reconcileSelectedItem() {
        guard let selectedItem else { return }
        let items = ProjectSearchKeyboardNavigator.visibleItems(
            groups: searchState.groups,
            collapsedFileURLs: collapsedFileURLs
        )
        if !items.contains(selectedItem) {
            self.selectedItem = nil
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isKeyboardNavigationEnabled, focusedField != nil else {
                return event
            }
            if let hostWindow, event.window !== hostWindow {
                return event
            }
            if let textView = event.window?.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                return event
            }

            let items = ProjectSearchKeyboardNavigator.visibleItems(
                groups: searchState.groups,
                collapsedFileURLs: collapsedFileURLs
            )
            guard !items.isEmpty else { return event }

            switch event.keyCode {
            case 125:
                selectedItem = ProjectSearchKeyboardNavigator.moveSelection(
                    current: selectedItem,
                    delta: 1,
                    items: items
                )
                focusedField = .results
                return nil
            case 126:
                selectedItem = ProjectSearchKeyboardNavigator.moveSelection(
                    current: selectedItem,
                    delta: -1,
                    items: items
                )
                focusedField = .results
                return nil
            case 123:
                guard focusedField == .results else { return event }
                let outcome = ProjectSearchKeyboardNavigator.handleLeftArrow(
                    current: selectedItem,
                    collapsedFileURLs: collapsedFileURLs
                )
                collapsedFileURLs = outcome.collapsedFileURLs
                selectedItem = outcome.selected
                return nil
            case 124:
                guard focusedField == .results else { return event }
                let outcome = ProjectSearchKeyboardNavigator.handleRightArrow(
                    current: selectedItem,
                    groups: searchState.groups,
                    collapsedFileURLs: collapsedFileURLs
                )
                collapsedFileURLs = outcome.collapsedFileURLs
                selectedItem = outcome.selected
                return nil
            case 36, 76:
                if let current = selectedItem {
                    activateNavigationItem(current)
                    return nil
                }
                if let firstMatch = searchState.groups.first?.matches.first {
                    selectedItem = .match(firstMatch)
                    onSelectMatch(firstMatch)
                    return nil
                }
                return event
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

    private func activateNavigationItem(_ item: ProjectSearchNavigationItem) {
        switch item {
        case .fileGroup(let url):
            toggleGroupCollapse(for: url)
        case .match(let match):
            onSelectMatch(match)
        }
    }

    private func triggerSearch(debounce: Duration? = .milliseconds(120)) {
        collapsedFileURLs = []
        selectedItem = nil
        searchState.runSearch(files: model.indexedFiles, debounce: debounce)
    }
}

private struct SearchOptionToggle: View {
    let label: String
    let helpText: String
    @Binding var isOn: Bool

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovered = false

    var body: some View {
        let discovery = surfaceTheme.discovery
        Button {
            isOn.toggle()
        } label: {
            Text(label)
                .font(.system(size: 11, weight: isOn ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(isOn ? discovery.activeToggleForeground : discovery.inactiveToggleForeground)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            isOn
                                ? discovery.activeToggleFill
                                : (isHovered ? discovery.rowHoverFill : discovery.inactiveToggleFill)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(
                            isOn ? discovery.activeToggleBorder : discovery.inactiveToggleBorder,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(helpText)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct SearchFilterField: View {
    let placeholder: String
    @Binding var text: String
    let accessibilityLabel: String

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(surfaceTheme.primaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : surfaceTheme.layeredSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
            )
            .accessibilityLabel(accessibilityLabel)
    }
}

private struct SearchFileGroupView: View {
    let group: ProjectSearchFileGroup
    let includeRootName: Bool
    let isCollapsed: Bool
    let selectedItem: ProjectSearchNavigationItem?
    let onToggleCollapse: () -> Void
    let onSelectMatch: (ProjectSearchLineMatch) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHeaderHovered = false

    private var isHeaderSelected: Bool {
        selectedItem == .fileGroup(group.file.url)
    }

    var body: some View {
        let discovery = surfaceTheme.discovery
        let displayPath = group.file.displayPath(includeRootName: includeRootName)
        VStack(alignment: .leading, spacing: 1) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHeaderSelected ? discovery.selectedRowSecondaryText : surfaceTheme.secondaryText)
                        .frame(width: 10)
                        .accessibilityHidden(true)

                    Image(systemName: FileTreeIcon.symbolName(for: group.file.url, isDirectory: false))
                        .font(.system(size: 11))
                        .foregroundStyle(isHeaderSelected ? discovery.selectedRowPrimaryText : surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    Text(group.file.fileName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isHeaderSelected ? discovery.selectedRowPrimaryText : surfaceTheme.primaryText)
                        .lineLimit(1)

                    Text(displayPath)
                        .font(.system(size: 10))
                        .foregroundStyle(isHeaderSelected ? discovery.selectedRowSecondaryText : surfaceTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Spacer(minLength: 4)

                    Text("\(group.matches.count)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(isHeaderSelected ? discovery.selectedRowPrimaryText : surfaceTheme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(
                                    isHeaderSelected
                                        ? discovery.selectedSnippetHighlightFill
                                        : surfaceTheme.divider.opacity(0.45)
                                )
                        )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background {
                    if isHeaderSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(discovery.selectedRowFill)
                    } else if isHeaderHovered {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(discovery.rowHoverFill)
                    }
                }
                .overlay {
                    if isHeaderSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(discovery.selectedRowBorder, lineWidth: 1)
                    }
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(ProjectSearchNavigationItem.fileGroup(group.file.url).id)
            .onHover { isHeaderHovered = $0 }
            .accessibilityLabel("\(group.file.fileName)，\(displayPath)，\(group.matches.count) 处匹配")
            .accessibilityValue(isCollapsed ? "已折叠" : "已展开")
            .accessibilityAddTraits(isHeaderSelected ? .isSelected : [])

            if !isCollapsed {
                ForEach(group.matches) { match in
                    SearchMatchRowView(
                        match: match,
                        isSelected: selectedItem == .match(match),
                        onSelect: { onSelectMatch(match) }
                    )
                }
            }
        }
    }
}

private struct SearchMatchRowView: View {
    let match: ProjectSearchLineMatch
    let isSelected: Bool
    let onSelect: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovered = false

    var body: some View {
        let discovery = surfaceTheme.discovery
        Button(action: onSelect) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(match.lineNumber)")
                    .font(.system(size: 10, design: .monospaced).monospacedDigit())
                    .foregroundStyle(isSelected ? discovery.selectedRowSecondaryText : surfaceTheme.secondaryText)
                    .frame(minWidth: 28, alignment: .trailing)

                Text(highlightedSnippet)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(discovery.selectedRowFill)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(discovery.rowHoverFill)
                }
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(discovery.selectedRowBorder, lineWidth: 1)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(ProjectSearchNavigationItem.match(match).id)
        .onHover { isHovered = $0 }
        .accessibilityLabel("第 \(match.lineNumber) 行，\(match.lineText)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var highlightedSnippet: AttributedString {
        let discovery = surfaceTheme.discovery
        var attributed = AttributedString(match.lineText)
        attributed.foregroundColor = isSelected ? discovery.selectedRowPrimaryText : surfaceTheme.primaryText
        let nsRange = NSRange(
            location: match.matchUTF16LocationInSnippet,
            length: match.matchUTF16LengthInSnippet
        )
        if let stringRange = Range(nsRange, in: match.lineText),
           let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
           let upper = AttributedString.Index(stringRange.upperBound, within: attributed) {
            attributed[lower..<upper].backgroundColor = isSelected
                ? discovery.selectedSnippetHighlightFill
                : discovery.snippetHighlightFill
            attributed[lower..<upper].foregroundColor = isSelected
                ? discovery.selectedSnippetHighlightText
                : discovery.snippetHighlightText
            attributed[lower..<upper].font = .system(size: 11, weight: .semibold, design: .monospaced)
        }
        return attributed
    }
}
