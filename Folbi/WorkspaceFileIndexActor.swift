import Foundation
import libgit2

struct NormalizedMatchKey: Sendable {
    let originalChars: [Character]
    let loweredChars: [String]

    init(_ text: String) {
        let chars = Array(text)
        self.originalChars = chars
        self.loweredChars = chars.map { $0.lowercased() }
    }
}

struct IndexedWorkspaceFile: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let rootURL: URL
    let rootName: String
    let relativePath: String
    let fileName: String
    let fileSize: Int
    let fileNameMatchKey: NormalizedMatchKey
    let relativePathMatchKey: NormalizedMatchKey

    var id: URL { url }

    init(url: URL, rootURL: URL, relativePath: String, fileSize: Int) {
        let standardizedURL = url.standardizedFileURL
        let standardizedRoot = rootURL.standardizedFileURL
        let resolvedRootName = standardizedRoot.lastPathComponent.isEmpty
            ? standardizedRoot.path
            : standardizedRoot.lastPathComponent
        let resolvedFileName = standardizedURL.lastPathComponent.isEmpty
            ? standardizedURL.path
            : standardizedURL.lastPathComponent

        self.url = standardizedURL
        self.rootURL = standardizedRoot
        self.rootName = resolvedRootName
        self.relativePath = relativePath
        self.fileName = resolvedFileName
        self.fileSize = max(0, fileSize)
        self.fileNameMatchKey = NormalizedMatchKey(resolvedFileName)
        self.relativePathMatchKey = NormalizedMatchKey(relativePath)
    }

    static func == (lhs: IndexedWorkspaceFile, rhs: IndexedWorkspaceFile) -> Bool {
        lhs.url == rhs.url
            && lhs.rootURL == rhs.rootURL
            && lhs.rootName == rhs.rootName
            && lhs.relativePath == rhs.relativePath
            && lhs.fileName == rhs.fileName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(rootURL)
        hasher.combine(rootName)
        hasher.combine(relativePath)
        hasher.combine(fileName)
    }

    func displayPath(includeRootName: Bool) -> String {
        includeRootName ? "\(rootName)/\(relativePath)" : relativePath
    }
}

struct WorkspaceFileIndexSnapshot: Equatable, Sendable {
    let files: [IndexedWorkspaceFile]
    let isCapped: Bool
}

private final class GitIgnoreMatcher {
    private var repo: OpaquePointer?
    private let rootPrefixComponents: [String]

    init?(rootURL: URL) {
        guard LibGit2Runtime.initialized else { return nil }

        var discovered = git_buf(ptr: nil, reserved: 0, size: 0)
        defer { git_buf_dispose(&discovered) }

        guard git_repository_discover(&discovered, rootURL.path, 0, nil) == Int32(GIT_OK.rawValue),
              let discoveredPath = discovered.ptr
        else {
            return nil
        }

        var openedRepo: OpaquePointer?
        guard git_repository_open(&openedRepo, discoveredPath) == Int32(GIT_OK.rawValue),
              let openedRepo
        else {
            return nil
        }

        guard let workdirPtr = git_repository_workdir(openedRepo) else {
            git_repository_free(openedRepo)
            return nil
        }

        let workdirURL = URL(fileURLWithPath: String(cString: workdirPtr), isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let workdirComponents = workdirURL.pathComponents
        let rootComponents = resolvedRoot.pathComponents

        guard rootComponents.starts(with: workdirComponents) else {
            git_repository_free(openedRepo)
            return nil
        }

        self.repo = openedRepo
        self.rootPrefixComponents = Array(rootComponents.dropFirst(workdirComponents.count))
    }

    deinit {
        close()
    }

    func close() {
        if let repo {
            git_repository_free(repo)
            self.repo = nil
        }
    }

    func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        guard let repo else { return false }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullRelativePath: String
        if rootPrefixComponents.isEmpty {
            fullRelativePath = trimmed
        } else if trimmed.isEmpty {
            fullRelativePath = rootPrefixComponents.joined(separator: "/")
        } else {
            fullRelativePath = (rootPrefixComponents + [trimmed]).joined(separator: "/")
        }
        guard !fullRelativePath.isEmpty else { return false }

        let queryPath = isDirectory ? "\(fullRelativePath)/" : fullRelativePath
        var ignored: Int32 = 0
        let status = git_ignore_path_is_ignored(&ignored, repo, queryPath)
        return status == Int32(GIT_OK.rawValue) && ignored != 0
    }
}

actor WorkspaceFileIndexActor {
    static let defaultMaxIndexedFiles = 50_000
    static let defaultExcludedDirectoryNames: Set<String> = [
        ".git",
        "node_modules",
        ".build",
        "DerivedData",
        "target",
        ".venv",
        "dist",
        "build",
        ".next",
        "Pods",
        ".swiftpm"
    ]

    private struct DirectoryIndexEntry: Sendable {
        let rootURL: URL
        let files: [IndexedWorkspaceFile]
        let subdirectories: [URL]
    }

    private let testDelay: Duration?
    private let scanObserver: (@Sendable (Bool) -> Void)?
    private let maxIndexedFiles: Int
    private var entriesByDirectory: [URL: DirectoryIndexEntry] = [:]
    private var indexedRootURLs: [URL] = []
    private var indexedIncludeIgnoredFiles = false
    private var capped = false

    init(
        testDelay: Duration? = nil,
        scanObserver: (@Sendable (Bool) -> Void)? = nil,
        maxIndexedFiles: Int = WorkspaceFileIndexActor.defaultMaxIndexedFiles
    ) {
        self.testDelay = testDelay
        self.scanObserver = scanObserver
        self.maxIndexedFiles = max(1, maxIndexedFiles)
    }

    func currentFiles() -> [IndexedWorkspaceFile] {
        flattenFiles()
    }

    func isIndexCapped() -> Bool {
        capped
    }

    func rebuild(roots: [URL], includeIgnoredFiles: Bool = false) async throws -> [IndexedWorkspaceFile] {
        try await rebuildSnapshot(roots: roots, includeIgnoredFiles: includeIgnoredFiles).files
    }

    func rebuildSnapshot(
        roots: [URL],
        includeIgnoredFiles: Bool = false
    ) async throws -> WorkspaceFileIndexSnapshot {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()

        let standardizedRoots = roots.map(\.standardizedFileURL)
        var nextEntries: [URL: DirectoryIndexEntry] = [:]
        var indexedCount = 0
        var reachedCap = false

        for rootURL in standardizedRoots {
            try Task.checkCancellation()
            let gitIgnore = includeIgnoredFiles ? nil : GitIgnoreMatcher(rootURL: rootURL)
            defer { gitIgnore?.close() }
            try scanSubtree(
                rootURL: rootURL,
                startingAt: rootURL,
                includeIgnoredFiles: includeIgnoredFiles,
                gitIgnore: gitIgnore,
                indexedCount: &indexedCount,
                reachedCap: &reachedCap,
                into: &nextEntries
            )
            if reachedCap {
                break
            }
        }
        try Task.checkCancellation()
        indexedRootURLs = standardizedRoots
        indexedIncludeIgnoredFiles = includeIgnoredFiles
        entriesByDirectory = nextEntries
        capped = reachedCap
        return WorkspaceFileIndexSnapshot(files: flattenFiles(), isCapped: reachedCap)
    }

    func applyChanges(
        _ changes: DirectoryChanges,
        roots: [URL],
        watchedRootURLs: [URL],
        includeIgnoredFiles: Bool = false
    ) async throws -> [IndexedWorkspaceFile] {
        try await applyChangesSnapshot(
            changes,
            roots: roots,
            watchedRootURLs: watchedRootURLs,
            includeIgnoredFiles: includeIgnoredFiles
        ).files
    }

    func applyChangesSnapshot(
        _ changes: DirectoryChanges,
        roots: [URL],
        watchedRootURLs: [URL],
        includeIgnoredFiles: Bool = false
    ) async throws -> WorkspaceFileIndexSnapshot {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()

        let standardizedRoots = roots.map(\.standardizedFileURL)
        guard !standardizedRoots.isEmpty else {
            indexedRootURLs = []
            indexedIncludeIgnoredFiles = includeIgnoredFiles
            entriesByDirectory = [:]
            capped = false
            return WorkspaceFileIndexSnapshot(files: [], isCapped: false)
        }

        if standardizedRoots != indexedRootURLs || includeIgnoredFiles != indexedIncludeIgnoredFiles {
            return try await rebuildSnapshot(
                roots: standardizedRoots,
                includeIgnoredFiles: includeIgnoredFiles
            )
        }

        switch changes {
        case .allRoots:
            return try await rebuildSnapshot(
                roots: standardizedRoots,
                includeIgnoredFiles: includeIgnoredFiles
            )
        case .directories(let directories):
            var gitIgnoreByRoot: [URL: GitIgnoreMatcher] = [:]
            defer {
                for matcher in gitIgnoreByRoot.values {
                    matcher.close()
                }
            }
            if !includeIgnoredFiles {
                for rootURL in standardizedRoots {
                    if let matcher = GitIgnoreMatcher(rootURL: rootURL) {
                        gitIgnoreByRoot[rootURL] = matcher
                    }
                }
            }

            let targets = autoreleasepool {
                resolveTargets(
                    directories: directories,
                    roots: standardizedRoots,
                    watchedRootURLs: watchedRootURLs,
                    includeIgnoredFiles: includeIgnoredFiles,
                    gitIgnoreByRoot: gitIgnoreByRoot
                )
            }

            var indexedCount = totalIndexedFileCount()
            var reachedCap = capped

            for target in targets {
                try Task.checkCancellation()
                let gitIgnore = gitIgnoreByRoot[target.rootURL]
                switch target.scope {
                case .subtree:
                    indexedCount -= pruneSubtree(at: target.directoryURL)
                    let isValidDirectory = target.directoryURL == target.rootURL
                        ? Self.isAccessibleDirectory(target.directoryURL)
                        : Self.isDirectoryExcludingSymlink(target.directoryURL)
                    if isValidDirectory {
                        try scanSubtree(
                            rootURL: target.rootURL,
                            startingAt: target.directoryURL,
                            includeIgnoredFiles: includeIgnoredFiles,
                            gitIgnore: gitIgnore,
                            indexedCount: &indexedCount,
                            reachedCap: &reachedCap,
                            into: &entriesByDirectory
                        )
                    }
                case .children:
                    try refreshDirectoryChildren(
                        rootURL: target.rootURL,
                        directoryURL: target.directoryURL,
                        includeIgnoredFiles: includeIgnoredFiles,
                        gitIgnore: gitIgnore,
                        indexedCount: &indexedCount,
                        reachedCap: &reachedCap
                    )
                }
            }
            try Task.checkCancellation()
            if indexedCount < maxIndexedFiles && !reachedCap {
                capped = false
            } else {
                capped = reachedCap || indexedCount >= maxIndexedFiles
            }
            return WorkspaceFileIndexSnapshot(files: flattenFiles(), isCapped: capped)
        }
    }

    private struct ResolvedTarget {
        let rootURL: URL
        let directoryURL: URL
        let scope: DirectoryChanges.Scope
    }

    private func resolveTargets(
        directories: [String: DirectoryChanges.Scope],
        roots: [URL],
        watchedRootURLs: [URL],
        includeIgnoredFiles: Bool,
        gitIgnoreByRoot: [URL: GitIgnoreMatcher]
    ) -> [ResolvedTarget] {
        var resolvedByDirectory: [URL: ResolvedTarget] = [:]
        let effectiveWatched = watchedRootURLs.count == roots.count ? watchedRootURLs : roots
        let rootPairs = zip(roots, effectiveWatched).map { rootURL, watchedURL in
            (rootURL, watchedURL.resolvingSymlinksInPath().pathComponents)
        }

        for (path, scope) in directories {
            let eventComponents = URL(fileURLWithPath: path, isDirectory: true)
                .resolvingSymlinksInPath().pathComponents
            for (rootURL, watchedComponents) in rootPairs {
                if eventComponents.starts(with: watchedComponents) {
                    let relativeComponents = Array(eventComponents.dropFirst(watchedComponents.count))
                    if shouldSkipRelativeDirectoryComponents(
                        relativeComponents,
                        includeIgnoredFiles: includeIgnoredFiles,
                        gitIgnore: gitIgnoreByRoot[rootURL]
                    ) {
                        continue
                    }
                    let targetURL = relativeComponents.reduce(rootURL) { partial, component in
                        partial.appendingPathComponent(component, isDirectory: true)
                    }.standardizedFileURL

                    if let existing = resolvedByDirectory[targetURL] {
                        if existing.scope != .subtree && scope == .subtree {
                            resolvedByDirectory[targetURL] = ResolvedTarget(
                                rootURL: rootURL,
                                directoryURL: targetURL,
                                scope: .subtree
                            )
                        }
                    } else {
                        resolvedByDirectory[targetURL] = ResolvedTarget(
                            rootURL: rootURL,
                            directoryURL: targetURL,
                            scope: scope
                        )
                    }
                } else if scope == .subtree, watchedComponents.starts(with: eventComponents) {
                    resolvedByDirectory[rootURL] = ResolvedTarget(
                        rootURL: rootURL,
                        directoryURL: rootURL,
                        scope: .subtree
                    )
                }
            }
        }

        return resolvedByDirectory.values.sorted { lhs, rhs in
            lhs.directoryURL.pathComponents.count < rhs.directoryURL.pathComponents.count
        }
    }

    private func shouldSkipRelativeDirectoryComponents(
        _ relativeComponents: [String],
        includeIgnoredFiles: Bool,
        gitIgnore: GitIgnoreMatcher?
    ) -> Bool {
        if relativeComponents.contains(".git") {
            return true
        }
        guard !includeIgnoredFiles else { return false }
        for component in relativeComponents {
            if Self.defaultExcludedDirectoryNames.contains(component) {
                return true
            }
        }
        guard let gitIgnore, !relativeComponents.isEmpty else { return false }
        var prefix = ""
        for component in relativeComponents {
            prefix = prefix.isEmpty ? component : "\(prefix)/\(component)"
            if gitIgnore.isIgnored(relativePath: prefix, isDirectory: true) {
                return true
            }
        }
        return false
    }

    private func refreshDirectoryChildren(
        rootURL: URL,
        directoryURL: URL,
        includeIgnoredFiles: Bool,
        gitIgnore: GitIgnoreMatcher?,
        indexedCount: inout Int,
        reachedCap: inout Bool
    ) throws {
        let isValidDirectory = directoryURL == rootURL
            ? Self.isAccessibleDirectory(directoryURL)
            : Self.isDirectoryExcludingSymlink(directoryURL)
        guard isValidDirectory else {
            indexedCount -= pruneSubtree(at: directoryURL)
            return
        }

        let previousEntry = entriesByDirectory[directoryURL]
        let previousSubdirectories = Set(previousEntry?.subdirectories ?? [])
        let previousFileCount = previousEntry?.files.count ?? 0
        indexedCount = max(0, indexedCount - previousFileCount)

        let remainingCapacity = max(0, maxIndexedFiles - indexedCount)
        let readResult = autoreleasepool {
            readDirectoryEntry(
                rootURL: rootURL,
                directoryURL: directoryURL,
                includeIgnoredFiles: includeIgnoredFiles,
                gitIgnore: gitIgnore,
                remainingCapacity: remainingCapacity
            )
        }
        guard let readResult else {
            entriesByDirectory.removeValue(forKey: directoryURL)
            for removed in previousSubdirectories {
                indexedCount -= pruneSubtree(at: removed)
            }
            return
        }

        entriesByDirectory[directoryURL] = readResult.entry
        indexedCount += readResult.entry.files.count
        if readResult.hitCap {
            reachedCap = true
        }
        let currentSubdirectories = Set(readResult.entry.subdirectories)

        for removed in previousSubdirectories.subtracting(currentSubdirectories) {
            indexedCount -= pruneSubtree(at: removed)
        }
        for added in currentSubdirectories.subtracting(previousSubdirectories) {
            if indexedCount >= maxIndexedFiles {
                reachedCap = true
                break
            }
            try Task.checkCancellation()
            try scanSubtree(
                rootURL: rootURL,
                startingAt: added,
                includeIgnoredFiles: includeIgnoredFiles,
                gitIgnore: gitIgnore,
                indexedCount: &indexedCount,
                reachedCap: &reachedCap,
                into: &entriesByDirectory
            )
        }
    }

    private func scanSubtree(
        rootURL: URL,
        startingAt directoryURL: URL,
        includeIgnoredFiles: Bool,
        gitIgnore: GitIgnoreMatcher?,
        indexedCount: inout Int,
        reachedCap: inout Bool,
        into storage: inout [URL: DirectoryIndexEntry]
    ) throws {
        var stack: [URL] = [directoryURL.standardizedFileURL]
        while let currentURL = stack.popLast() {
            if indexedCount >= maxIndexedFiles {
                reachedCap = true
                break
            }
            try Task.checkCancellation()
            let remainingCapacity = max(0, maxIndexedFiles - indexedCount)
            let readResult = autoreleasepool {
                readDirectoryEntry(
                    rootURL: rootURL,
                    directoryURL: currentURL,
                    includeIgnoredFiles: includeIgnoredFiles,
                    gitIgnore: gitIgnore,
                    remainingCapacity: remainingCapacity
                )
            }
            guard let readResult else { continue }
            storage[currentURL] = readResult.entry
            indexedCount += readResult.entry.files.count
            if readResult.hitCap {
                reachedCap = true
                break
            }
            for childDirectory in readResult.entry.subdirectories.reversed() {
                stack.append(childDirectory)
            }
        }
    }

    private struct ReadDirectoryResult {
        let entry: DirectoryIndexEntry
        let hitCap: Bool
    }

    private func readDirectoryEntry(
        rootURL: URL,
        directoryURL: URL,
        includeIgnoredFiles: Bool,
        gitIgnore: GitIgnoreMatcher?,
        remainingCapacity: Int
    ) -> ReadDirectoryResult? {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let childURLs = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return nil
        }

        let keySet = Set(keys)
        var files: [IndexedWorkspaceFile] = []
        var subdirectories: [URL] = []
        var hitCap = false

        for childURL in childURLs {
            guard let values = try? childURL.resourceValues(forKeys: keySet) else { continue }
            if values.isSymbolicLink == true {
                continue
            }
            let standardizedChild = childURL.standardizedFileURL
            if values.isDirectory == true {
                let directoryName = standardizedChild.lastPathComponent
                if directoryName == ".git" {
                    continue
                }
                if !includeIgnoredFiles {
                    if Self.defaultExcludedDirectoryNames.contains(directoryName) {
                        continue
                    }
                    let relativePath = Self.relativePath(of: standardizedChild, under: rootURL)
                    if let gitIgnore, gitIgnore.isIgnored(relativePath: relativePath, isDirectory: true) {
                        continue
                    }
                }
                subdirectories.append(standardizedChild)
            } else if values.isRegularFile == true {
                let relativePath = Self.relativePath(of: standardizedChild, under: rootURL)
                if !includeIgnoredFiles,
                   let gitIgnore,
                   gitIgnore.isIgnored(relativePath: relativePath, isDirectory: false) {
                    continue
                }
                if files.count >= remainingCapacity {
                    hitCap = true
                    break
                }
                files.append(
                    IndexedWorkspaceFile(
                        url: standardizedChild,
                        rootURL: rootURL,
                        relativePath: relativePath,
                        fileSize: values.fileSize ?? 0
                    )
                )
            }
        }

        return ReadDirectoryResult(
            entry: DirectoryIndexEntry(
                rootURL: rootURL,
                files: files,
                subdirectories: hitCap ? [] : subdirectories
            ),
            hitCap: hitCap
        )
    }

    @discardableResult
    private func pruneSubtree(at directoryURL: URL) -> Int {
        let targetComponents = directoryURL.standardizedFileURL.pathComponents
        var removedFileCount = 0
        entriesByDirectory = entriesByDirectory.filter { key, entry in
            if key.pathComponents.starts(with: targetComponents) {
                removedFileCount += entry.files.count
                return false
            }
            return true
        }
        return removedFileCount
    }

    private func totalIndexedFileCount() -> Int {
        entriesByDirectory.values.reduce(0) { $0 + $1.files.count }
    }

    private func flattenFiles() -> [IndexedWorkspaceFile] {
        var allFiles: [IndexedWorkspaceFile] = []
        allFiles.reserveCapacity(totalIndexedFileCount())
        for entry in entriesByDirectory.values {
            allFiles.append(contentsOf: entry.files)
        }
        allFiles.sort { lhs, rhs in
            if lhs.rootURL != rhs.rootURL {
                let lhsIndex = indexedRootURLs.firstIndex(of: lhs.rootURL) ?? Int.max
                let rhsIndex = indexedRootURLs.firstIndex(of: rhs.rootURL) ?? Int.max
                if lhsIndex != rhsIndex {
                    return lhsIndex < rhsIndex
                }
            }
            return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
        }
        return allFiles
    }

    private func notifyObserver() {
        scanObserver?(Self.isRunningOnMainThread())
    }

    private nonisolated static func isRunningOnMainThread() -> Bool {
        Thread.isMainThread
    }

    private nonisolated static func isAccessibleDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private nonisolated static func isDirectoryExcludingSymlink(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private nonisolated static func relativePath(of fileURL: URL, under rootURL: URL) -> String {
        let rootComponents = rootURL.pathComponents
        let fileComponents = fileURL.pathComponents
        if fileComponents.starts(with: rootComponents) {
            return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
        }
        return fileURL.lastPathComponent
    }
}
