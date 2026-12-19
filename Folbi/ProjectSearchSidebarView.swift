import SwiftUI

extension Notification.Name {
    static let focusProjectSearch = Notification.Name("FolbiFocusProjectSearch")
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
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var searchState: ProjectSearchState
    let focusTrigger: Int
    let onSelectMatch: (ProjectSearchLineMatch) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @FocusState private var isQueryFocused: Bool
    @State private var showsFilterFields = false
    @State private var collapsedFileURLs: Set<URL> = []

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
                        .focused($isQueryFocused)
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

                    Button {
                        showsFilterFields.toggle()
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(hasActiveGlobs ? surfaceTheme.accent : surfaceTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .help("包含/排除文件过滤")
                    .accessibilityLabel("展开或折叠文件过滤")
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
                Text("没有找到匹配结果")
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(searchState.groups) { group in
                            SearchFileGroupView(
                                group: group,
                                includeRootName: model.roots.count > 1,
                                isCollapsed: collapsedFileURLs.contains(group.file.url),
                                onToggleCollapse: {
                                    if collapsedFileURLs.contains(group.file.url) {
                                        collapsedFileURLs.remove(group.file.url)
                                    } else {
                                        collapsedFileURLs.insert(group.file.url)
                                    }
                                },
                                onSelectMatch: onSelectMatch
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { isQueryFocused = true }
        .onChange(of: focusTrigger) { _ in isQueryFocused = true }
        .onChange(of: searchState.queryText) { _ in triggerSearch() }
        .onChange(of: searchState.isCaseSensitive) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.isWholeWord) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.isRegularExpression) { _ in triggerSearch(debounce: nil) }
        .onChange(of: searchState.includeGlob) { _ in triggerSearch() }
        .onChange(of: searchState.excludeGlob) { _ in triggerSearch() }
        .onChange(of: model.indexedFiles) { _ in
            if !searchState.queryText.isEmpty {
                triggerSearch(debounce: .milliseconds(80))
            }
        }
    }

    private var hasActiveGlobs: Bool {
        !searchState.includeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !searchState.excludeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private func triggerSearch(debounce: Duration? = .milliseconds(120)) {
        collapsedFileURLs = []
        searchState.runSearch(files: model.indexedFiles, debounce: debounce)
    }
}

private struct SearchOptionToggle: View {
    let label: String
    let helpText: String
    @Binding var isOn: Bool

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Text(label)
                .font(.system(size: 11, weight: isOn ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(isOn ? surfaceTheme.accent : surfaceTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isOn ? surfaceTheme.accent.opacity(0.15) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(
                            isOn ? surfaceTheme.accent.opacity(0.5) : surfaceTheme.divider,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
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
    let onToggleCollapse: () -> Void
    let onSelectMatch: (ProjectSearchLineMatch) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .frame(width: 10)
                        .accessibilityHidden(true)

                    Image(systemName: FileTreeIcon.symbolName(for: group.file.url, isDirectory: false))
                        .font(.system(size: 11))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    Text(group.file.fileName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(surfaceTheme.primaryText)
                        .lineLimit(1)

                    Text(group.file.displayPath(includeRootName: includeRootName))
                        .font(.system(size: 10))
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Spacer(minLength: 4)

                    Text("\(group.matches.count)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(surfaceTheme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(surfaceTheme.divider.opacity(0.45))
                        )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                ForEach(group.matches) { match in
                    Button {
                        onSelectMatch(match)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(match.lineNumber)")
                                .font(.system(size: 10, design: .monospaced).monospacedDigit())
                                .foregroundStyle(surfaceTheme.secondaryText)
                                .frame(minWidth: 28, alignment: .trailing)

                            Text(highlightedSnippet(for: match))
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 18)
                        .padding(.trailing, 8)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("第 \(match.lineNumber) 行，\(match.lineText)")
                }
            }
        }
    }

    private func highlightedSnippet(for match: ProjectSearchLineMatch) -> AttributedString {
        var attributed = AttributedString(match.lineText)
        attributed.foregroundColor = surfaceTheme.primaryText
        let nsRange = NSRange(
            location: match.matchUTF16LocationInSnippet,
            length: match.matchUTF16LengthInSnippet
        )
        if let stringRange = Range(nsRange, in: match.lineText),
           let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
           let upper = AttributedString.Index(stringRange.upperBound, within: attributed) {
            attributed[lower..<upper].backgroundColor = surfaceTheme.accent.opacity(0.24)
            attributed[lower..<upper].foregroundColor = surfaceTheme.primaryText
            attributed[lower..<upper].font = .system(size: 11, weight: .semibold, design: .monospaced)
        }
        return attributed
    }
}
