import SwiftUI

extension Notification.Name {
    static let focusProjectSearch = Notification.Name("FolbiFocusProjectSearch")
    static let focusProjectReplace = Notification.Name("FolbiFocusProjectReplace")
}

enum ProjectSearchFocusTarget: Hashable {
    case query
    case replace
}

@MainActor
final class ProjectSearchState: ObservableObject {
    @Published var queryText = ""
    @Published var replacementText = ""
    @Published var isReplaceExpanded = false
    @Published var isCaseSensitive = false
    @Published var isWholeWord = false
    @Published var isRegularExpression = false
    @Published var includeGlob = ""
    @Published var excludeGlob = ""

    @Published private(set) var groups: [ProjectSearchFileGroup] = []
    @Published private(set) var isSearching = false
    @Published private(set) var isReplacing = false
    @Published private(set) var totalMatches = 0
    @Published private(set) var searchedFileCount = 0
    @Published private(set) var isTruncated = false
    @Published private(set) var regexError: String?
    @Published private(set) var lastReplaceSummary: ProjectReplaceSummary?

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

    var hasActiveGlobs: Bool {
        !includeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !excludeGlob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canReplaceAll: Bool {
        guard !queryText.isEmpty,
              regexError == nil,
              !isSearching,
              !isReplacing,
              !groups.isEmpty else {
            return false
        }
        if isTruncated && !hasActiveGlobs {
            return false
        }
        return true
    }

    var canReplaceSingle: Bool {
        !queryText.isEmpty && regexError == nil && !isReplacing
    }

    var expectedFingerprints: [URL: FileFingerprint] {
        var result: [URL: FileFingerprint] = [:]
        for group in groups {
            if let fingerprint = group.fingerprint {
                result[group.file.url] = fingerprint
            }
        }
        return result
    }

    func runSearch(
        files: [IndexedWorkspaceFile],
        openTabBuffers: [URL: String] = [:],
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

            let stream = await actor.search(
                query: query,
                files: files,
                openTabBuffers: openTabBuffers
            )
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

    func setReplacing(_ replacing: Bool) {
        isReplacing = replacing
    }

    func recordReplaceSummary(_ summary: ProjectReplaceSummary) {
        lastReplaceSummary = summary
    }

    func dismissReplaceSummary() {
        lastReplaceSummary = nil
    }

    func performReplace(
        in model: WorkspaceModel,
        scope: ProjectReplaceScope
    ) async -> ProjectReplaceSummary {
        isReplacing = true
        let query = currentQuery
        let replacement = replacementText
        let fingerprints = expectedFingerprints
        let summary = await model.replaceProjectMatches(
            query: query,
            replacement: replacement,
            scope: scope,
            expectedFingerprints: fingerprints,
            searchActor: searchActor
        )
        isReplacing = false
        lastReplaceSummary = summary
        if summary.regexError == nil {
            runSearch(
                files: model.indexedFiles,
                openTabBuffers: model.openDocumentBuffers,
                debounce: nil
            )
        }
        return summary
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
        lastReplaceSummary = nil
    }

    func waitForSearchIdle() async {
        await searchTask?.value
    }
}

struct ProjectSearchSidebarView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var searchState: ProjectSearchState
    let focusTrigger: Int
    let focusTarget: ProjectSearchFocusTarget
    let onSelectMatch: (ProjectSearchLineMatch) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @FocusState private var focusedField: ProjectSearchFocusTarget?
    @State private var showsFilterFields = false
    @State private var collapsedFileURLs: Set<URL> = []
    @State private var isReplaceAllConfirmationPresented = false

    init(
        model: WorkspaceModel,
        searchState: ProjectSearchState,
        focusTrigger: Int,
        focusTarget: ProjectSearchFocusTarget = .query,
        onSelectMatch: @escaping (ProjectSearchLineMatch) -> Void
    ) {
        self.model = model
        self.searchState = searchState
        self.focusTrigger = focusTrigger
        self.focusTarget = focusTarget
        self.onSelectMatch = onSelectMatch
    }

    var body: some View {
        let previewConfig = activeReplacePreviewConfig

        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    Button {
                        searchState.isReplaceExpanded.toggle()
                    } label: {
                        Image(systemName: searchState.isReplaceExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(surfaceTheme.secondaryText)
                            .frame(width: 14, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(searchState.isReplaceExpanded ? "折叠替换" : "展开替换（⌘⇧H）")
                    .accessibilityLabel("展开或折叠替换")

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
                }

                if searchState.isReplaceExpanded {
                    HStack(spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("替换为…", text: $searchState.replacementText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(surfaceTheme.primaryText)
                                .focused($focusedField, equals: .replace)
                                .accessibilityLabel("替换文本")

                            if !searchState.replacementText.isEmpty {
                                Button {
                                    searchState.replacementText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(surfaceTheme.secondaryText)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("清空替换文本")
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

                        Button("全部替换") {
                            if searchState.groups.count > 1 {
                                isReplaceAllConfirmationPresented = true
                            } else {
                                runReplaceAll()
                            }
                        }
                        .controlSize(.small)
                        .disabled(!searchState.canReplaceAll)
                        .help(replaceAllHelpText)
                        .accessibilityLabel("全部替换")
                    }
                    .padding(.leading, 18)
                }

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
                            .foregroundStyle(searchState.hasActiveGlobs ? surfaceTheme.accent : surfaceTheme.secondaryText)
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
            replaceSummaryBanner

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
                                replacePreview: previewConfig,
                                canReplace: searchState.isReplaceExpanded && searchState.canReplaceSingle,
                                onToggleCollapse: {
                                    if collapsedFileURLs.contains(group.file.url) {
                                        collapsedFileURLs.remove(group.file.url)
                                    } else {
                                        collapsedFileURLs.insert(group.file.url)
                                    }
                                },
                                onSelectMatch: onSelectMatch,
                                onReplaceFile: {
                                    Task { @MainActor in
                                        _ = await searchState.performReplace(
                                            in: model,
                                            scope: .singleFile(group.file)
                                        )
                                    }
                                },
                                onReplaceMatch: { match in
                                    Task { @MainActor in
                                        _ = await searchState.performReplace(
                                            in: model,
                                            scope: .singleMatch(file: group.file, match: match)
                                        )
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focusedField = focusTarget }
        .onChange(of: focusTrigger) { _ in focusedField = focusTarget }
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
        .alert("确认全部替换", isPresented: $isReplaceAllConfirmationPresented) {
            Button("全部替换", role: .destructive) {
                runReplaceAll()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(searchState.groups.count) 个文件中替换 \(searchState.totalMatches) 处匹配。")
        }
    }

    private var activeReplacePreviewConfig: ReplacePreviewConfig? {
        guard searchState.isReplaceExpanded,
              !searchState.queryText.isEmpty,
              searchState.regexError == nil else {
            return nil
        }
        let query = searchState.currentQuery
        let compiledRegex: NSRegularExpression? = query.isRegularExpression
            ? (try? ProjectSearchActor.compileRegex(for: query))
            : nil
        return ReplacePreviewConfig(
            query: query,
            replacement: searchState.replacementText,
            compiledRegex: compiledRegex
        )
    }

    private var replaceAllHelpText: String {
        if searchState.isTruncated && !searchState.hasActiveGlobs {
            return "结果已达上限，请先设置文件过滤以缩小范围"
        }
        return "替换所有匹配项"
    }

    private func runReplaceAll() {
        Task { @MainActor in
            _ = await searchState.performReplace(
                in: model,
                scope: .allFiles(model.indexedFiles)
            )
        }
    }

    @ViewBuilder
    private var statusHeader: some View {
        if !searchState.queryText.isEmpty {
            HStack(spacing: 6) {
                if searchState.isReplacing {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在替换…")
                } else if searchState.isSearching {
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

    @ViewBuilder
    private var replaceSummaryBanner: some View {
        if let summary = searchState.lastReplaceSummary {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: summary.hasSkippedFiles || summary.regexError != nil
                          ? "exclamationmark.triangle.fill"
                          : "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(summary.hasSkippedFiles || summary.regexError != nil ? .orange : .green)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        if let regexError = summary.regexError {
                            Text("替换失败：\(regexError)")
                                .font(.caption2)
                                .foregroundStyle(surfaceTheme.primaryText)
                        } else if summary.modifiedFileCount > 0 {
                            Text("已在 \(summary.modifiedFileCount) 个文件中替换 \(summary.replacedMatchCount) 处匹配")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(surfaceTheme.primaryText)
                        } else if !summary.hasSkippedFiles {
                            Text("没有可替换的匹配项")
                                .font(.caption2)
                                .foregroundStyle(surfaceTheme.secondaryText)
                        }

                        if !summary.skippedFiles.isEmpty {
                            Text("已跳过 \(summary.skippedFiles.count) 个冲突或受限文件：")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                            ForEach(summary.skippedFiles.prefix(5)) { skipped in
                                Text("\(skipped.relativePath)（\(skipped.reason.displayMessage)）")
                                    .font(.caption2)
                                    .foregroundStyle(surfaceTheme.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if summary.skippedFiles.count > 5 {
                                Text("另有 \(summary.skippedFiles.count - 5) 个文件已跳过")
                                    .font(.caption2)
                                    .foregroundStyle(surfaceTheme.secondaryText)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    Button {
                        searchState.dismissReplaceSummary()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(surfaceTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭替换结果提示")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(surfaceTheme.layeredSurface.opacity(0.65))

            Divider()
                .overlay(surfaceTheme.divider)
        }
    }

    private func triggerSearch(debounce: Duration? = .milliseconds(120)) {
        collapsedFileURLs = []
        searchState.runSearch(
            files: model.indexedFiles,
            openTabBuffers: model.openDocumentBuffers,
            debounce: debounce
        )
    }
}

private struct ReplacePreviewConfig {
    let query: ProjectSearchQuery
    let replacement: String
    let compiledRegex: NSRegularExpression?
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
    let replacePreview: ReplacePreviewConfig?
    let canReplace: Bool
    let onToggleCollapse: () -> Void
    let onSelectMatch: (ProjectSearchLineMatch) -> Void
    let onReplaceFile: () -> Void
    let onReplaceMatch: (ProjectSearchLineMatch) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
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
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if canReplace {
                    Button(action: onReplaceFile) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(surfaceTheme.secondaryText)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("替换此文件中的全部匹配")
                    .accessibilityLabel("替换 \(group.file.fileName) 中的全部匹配")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            if !isCollapsed {
                ForEach(group.matches) { match in
                    HStack(alignment: .center, spacing: 4) {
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
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("第 \(match.lineNumber) 行，\(match.lineText)")

                        if canReplace {
                            Button {
                                onReplaceMatch(match)
                            } label: {
                                Image(systemName: "arrow.right.arrow.left")
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(surfaceTheme.secondaryText)
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("替换此匹配")
                            .accessibilityLabel("替换第 \(match.lineNumber) 行匹配")
                        }
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 8)
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private func highlightedSnippet(for match: ProjectSearchLineMatch) -> AttributedString {
        let nsRange = NSRange(
            location: match.matchUTF16LocationInSnippet,
            length: match.matchUTF16LengthInSnippet
        )
        guard let stringRange = Range(nsRange, in: match.lineText) else {
            var fallback = AttributedString(match.lineText)
            fallback.foregroundColor = surfaceTheme.primaryText
            return fallback
        }

        if let replacePreview,
           let previewText = ProjectSearchActor.previewReplacement(
               for: match,
               query: replacePreview.query,
               replacement: replacePreview.replacement,
               compiledRegex: replacePreview.compiledRegex
           ) {
            var result = AttributedString(String(match.lineText[..<stringRange.lowerBound]))
            result.foregroundColor = surfaceTheme.primaryText

            var removed = AttributedString(String(match.lineText[stringRange]))
            removed.foregroundColor = surfaceTheme.secondaryText
            removed.backgroundColor = Color.red.opacity(0.18)
            removed.strikethroughStyle = .single
            result.append(removed)

            if !previewText.isEmpty {
                var inserted = AttributedString(previewText)
                inserted.foregroundColor = surfaceTheme.primaryText
                inserted.backgroundColor = Color.green.opacity(0.22)
                inserted.font = .system(size: 11, weight: .semibold, design: .monospaced)
                result.append(inserted)
            }

            var suffix = AttributedString(String(match.lineText[stringRange.upperBound...]))
            suffix.foregroundColor = surfaceTheme.primaryText
            result.append(suffix)
            return result
        }

        var attributed = AttributedString(match.lineText)
        attributed.foregroundColor = surfaceTheme.primaryText
        if let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
           let upper = AttributedString.Index(stringRange.upperBound, within: attributed) {
            attributed[lower..<upper].backgroundColor = surfaceTheme.accent.opacity(0.24)
            attributed[lower..<upper].foregroundColor = surfaceTheme.primaryText
            attributed[lower..<upper].font = .system(size: 11, weight: .semibold, design: .monospaced)
        }
        return attributed
    }
}
