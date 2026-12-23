import Foundation

struct QuickOpenSearchKey: Sendable {
    let isASCII: Bool
    let characterCount: Int
    let asciiMask: UInt64
    let originalBytes: [UInt8]
    let loweredBytes: [UInt8]
    let originalChars: [Character]
    let loweredChars: [String]

    init(_ string: String) {
        let utf8View = string.utf8
        var allASCII = true
        for byte in utf8View {
            if byte >= 0x80 || byte == 0x0D {
                allASCII = false
                break
            }
        }

        if allASCII {
            var original: [UInt8] = []
            var lowered: [UInt8] = []
            original.reserveCapacity(utf8View.count)
            lowered.reserveCapacity(utf8View.count)
            var mask: UInt64 = 0
            for byte in utf8View {
                original.append(byte)
                let loweredByte: UInt8 = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
                lowered.append(loweredByte)
                mask |= Self.asciiBit(for: loweredByte)
            }
            self.isASCII = true
            self.characterCount = original.count
            self.asciiMask = mask
            self.originalBytes = original
            self.loweredBytes = lowered
            self.originalChars = []
            self.loweredChars = []
        } else {
            let chars = Array(string)
            self.isASCII = false
            self.characterCount = chars.count
            self.asciiMask = 0
            self.originalBytes = []
            self.loweredBytes = []
            self.originalChars = chars
            self.loweredChars = chars.map { $0.lowercased() }
        }
    }

    @inline(__always)
    static func asciiBit(for loweredByte: UInt8) -> UInt64 {
        UInt64(1) &<< UInt64(loweredByte & 63)
    }
}

struct IndexedWorkspaceFile: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let rootURL: URL
    let rootName: String
    let relativePath: String
    let fileName: String
    let fileSize: Int
    let fileNameLength: Int
    let multiRootDisplayPath: String
    let fileNameSearchKey: QuickOpenSearchKey
    let relativePathSearchKey: QuickOpenSearchKey
    let multiRootDisplayPathSearchKey: QuickOpenSearchKey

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
        let resolvedMultiRootPath = "\(resolvedRootName)/\(relativePath)"
        let resolvedFileNameKey = QuickOpenSearchKey(resolvedFileName)

        self.url = standardizedURL
        self.rootURL = standardizedRoot
        self.rootName = resolvedRootName
        self.relativePath = relativePath
        self.fileName = resolvedFileName
        self.fileSize = max(0, fileSize)
        self.fileNameLength = resolvedFileNameKey.characterCount
        self.multiRootDisplayPath = resolvedMultiRootPath
        self.fileNameSearchKey = resolvedFileNameKey
        self.relativePathSearchKey = QuickOpenSearchKey(relativePath)
        self.multiRootDisplayPathSearchKey = QuickOpenSearchKey(resolvedMultiRootPath)
    }

    func displayPath(includeRootName: Bool) -> String {
        includeRootName ? multiRootDisplayPath : relativePath
    }

    func displayPathSearchKey(includeRootName: Bool) -> QuickOpenSearchKey {
        includeRootName ? multiRootDisplayPathSearchKey : relativePathSearchKey
    }

    static func == (lhs: IndexedWorkspaceFile, rhs: IndexedWorkspaceFile) -> Bool {
        lhs.url == rhs.url
            && lhs.rootURL == rhs.rootURL
            && lhs.rootName == rhs.rootName
            && lhs.relativePath == rhs.relativePath
            && lhs.fileName == rhs.fileName
            && lhs.fileSize == rhs.fileSize
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(rootURL)
        hasher.combine(rootName)
        hasher.combine(relativePath)
        hasher.combine(fileName)
        hasher.combine(fileSize)
    }
}

actor WorkspaceFileIndexActor {
    private struct DirectoryIndexEntry: Sendable {
        let rootURL: URL
        let files: [IndexedWorkspaceFile]
        let subdirectories: [URL]
    }

    private let testDelay: Duration?
    private let scanObserver: (@Sendable (Bool) -> Void)?
    private var entriesByDirectory: [URL: DirectoryIndexEntry] = [:]
    private var indexedRootURLs: [URL] = []

    init(
        testDelay: Duration? = nil,
        scanObserver: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.testDelay = testDelay
        self.scanObserver = scanObserver
    }

    func currentFiles() -> [IndexedWorkspaceFile] {
        flattenFiles()
    }

    func rebuild(roots: [URL]) async throws -> [IndexedWorkspaceFile] {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()

        let standardizedRoots = roots.map(\.standardizedFileURL)
        var nextEntries: [URL: DirectoryIndexEntry] = [:]
        for rootURL in standardizedRoots {
            try Task.checkCancellation()
            try scanSubtree(rootURL: rootURL, startingAt: rootURL, into: &nextEntries)
        }
        try Task.checkCancellation()
        indexedRootURLs = standardizedRoots
        entriesByDirectory = nextEntries
        return flattenFiles()
    }

    func applyChanges(
        _ changes: DirectoryChanges,
        roots: [URL],
        watchedRootURLs: [URL]
    ) async throws -> [IndexedWorkspaceFile] {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()

        let standardizedRoots = roots.map(\.standardizedFileURL)
        guard !standardizedRoots.isEmpty else {
            indexedRootURLs = []
            entriesByDirectory = [:]
            return []
        }

        if standardizedRoots != indexedRootURLs {
            return try await rebuild(roots: standardizedRoots)
        }

        switch changes {
        case .allRoots:
            return try await rebuild(roots: standardizedRoots)
        case .directories(let directories):
            let targets = autoreleasepool {
                resolveTargets(
                    directories: directories,
                    roots: standardizedRoots,
                    watchedRootURLs: watchedRootURLs
                )
            }
            for target in targets {
                try Task.checkCancellation()
                switch target.scope {
                case .subtree:
                    pruneSubtree(at: target.directoryURL)
                    let isValidDirectory = target.directoryURL == target.rootURL
                        ? Self.isAccessibleDirectory(target.directoryURL)
                        : Self.isDirectoryExcludingSymlink(target.directoryURL)
                    if isValidDirectory {
                        try scanSubtree(
                            rootURL: target.rootURL,
                            startingAt: target.directoryURL,
                            into: &entriesByDirectory
                        )
                    }
                case .children:
                    try refreshDirectoryChildren(
                        rootURL: target.rootURL,
                        directoryURL: target.directoryURL
                    )
                }
            }
            try Task.checkCancellation()
            return flattenFiles()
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
        watchedRootURLs: [URL]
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
                    if relativeComponents.contains(".git") {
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

    private func refreshDirectoryChildren(rootURL: URL, directoryURL: URL) throws {
        let isValidDirectory = directoryURL == rootURL
            ? Self.isAccessibleDirectory(directoryURL)
            : Self.isDirectoryExcludingSymlink(directoryURL)
        guard isValidDirectory else {
            pruneSubtree(at: directoryURL)
            return
        }

        let previousSubdirectories = Set(entriesByDirectory[directoryURL]?.subdirectories ?? [])
        let entry = autoreleasepool {
            readDirectoryEntry(rootURL: rootURL, directoryURL: directoryURL)
        }
        guard let entry else {
            pruneSubtree(at: directoryURL)
            return
        }

        entriesByDirectory[directoryURL] = entry
        let currentSubdirectories = Set(entry.subdirectories)

        for removed in previousSubdirectories.subtracting(currentSubdirectories) {
            pruneSubtree(at: removed)
        }
        for added in currentSubdirectories.subtracting(previousSubdirectories) {
            try Task.checkCancellation()
            try scanSubtree(rootURL: rootURL, startingAt: added, into: &entriesByDirectory)
        }
    }

    private func scanSubtree(
        rootURL: URL,
        startingAt directoryURL: URL,
        into storage: inout [URL: DirectoryIndexEntry]
    ) throws {
        var stack: [URL] = [directoryURL.standardizedFileURL]
        while let currentURL = stack.popLast() {
            try Task.checkCancellation()
            let entry = autoreleasepool {
                readDirectoryEntry(rootURL: rootURL, directoryURL: currentURL)
            }
            guard let entry else { continue }
            storage[currentURL] = entry
            for childDirectory in entry.subdirectories.reversed() {
                stack.append(childDirectory)
            }
        }
    }

    private func readDirectoryEntry(rootURL: URL, directoryURL: URL) -> DirectoryIndexEntry? {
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

        for childURL in childURLs {
            guard let values = try? childURL.resourceValues(forKeys: keySet) else { continue }
            if values.isSymbolicLink == true {
                continue
            }
            let standardizedChild = childURL.standardizedFileURL
            if values.isDirectory == true {
                if standardizedChild.lastPathComponent == ".git" {
                    continue
                }
                subdirectories.append(standardizedChild)
            } else if values.isRegularFile == true {
                let relativePath = Self.relativePath(of: standardizedChild, under: rootURL)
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

        return DirectoryIndexEntry(
            rootURL: rootURL,
            files: files,
            subdirectories: subdirectories
        )
    }

    private func pruneSubtree(at directoryURL: URL) {
        let targetComponents = directoryURL.standardizedFileURL.pathComponents
        entriesByDirectory = entriesByDirectory.filter { key, _ in
            !key.pathComponents.starts(with: targetComponents)
        }
    }

    private func flattenFiles() -> [IndexedWorkspaceFile] {
        var allFiles: [IndexedWorkspaceFile] = []
        allFiles.reserveCapacity(entriesByDirectory.values.reduce(0) { $0 + $1.files.count })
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
