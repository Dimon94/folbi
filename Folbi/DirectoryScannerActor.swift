import CoreServices
import Foundation

struct DirectoryEntrySnapshot: Equatable, Sendable {
    let url: URL
    let isDirectory: Bool

    var name: String {
        url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    init(url: URL, isDirectory: Bool) {
        self.url = url.standardizedFileURL
        self.isDirectory = isDirectory
    }
}

struct LoadedDirectoryDescriptor: Sendable {
    let url: URL
    let isLoaded: Bool
    let loadedChildren: [LoadedDirectoryDescriptor]
}

enum DirectoryChanges: Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        case children
        case subtree
    }

    case directories([String: Scope])
    case allRoots

    var isAllRoots: Bool {
        if case .allRoots = self {
            return true
        }
        return false
    }

    init(paths: UnsafeRawPointer, flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        let droppedEvents = FSEventStreamEventFlags(
            kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagEventIdsWrapped
        )
        let subtreeEvent = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
        )
        let directory = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        let directoryReplacement = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCreated
        )

        var directories: [String: Scope] = [:]
        for index in 0..<count {
            let flag = flags[index]
            if flag & droppedEvents != 0 {
                self = .allRoots
                return
            }

            let path = String(cString: paths[index])
            if flag & subtreeEvent != 0 {
                directories[path] = .subtree
                continue
            }

            let parent = (path as NSString).deletingLastPathComponent
            if directories[parent] == nil {
                directories[parent] = .children
            }
            if flag & directory != 0, flag & directoryReplacement != 0 {
                directories[path] = .subtree
            }
        }
        self = .directories(directories)
    }

    struct FileMatcher: Sendable {
        private struct Entry: Sendable {
            let components: [String]
            let scope: Scope
        }

        private let isAllRoots: Bool
        private let entries: [Entry]

        fileprivate init(changes: DirectoryChanges) {
            switch changes {
            case .allRoots:
                isAllRoots = true
                entries = []
            case .directories(let directories):
                isAllRoots = false
                entries = directories.map { path, scope in
                    let components = URL(fileURLWithPath: path, isDirectory: true)
                        .standardizedFileURL
                        .resolvingSymlinksInPath()
                        .pathComponents
                    return Entry(components: components, scope: scope)
                }
            }
        }

        func matches(fileURL: URL) -> Bool {
            if isAllRoots {
                return true
            }
            guard !entries.isEmpty else {
                return false
            }
            let standardized = fileURL.standardizedFileURL
            let parentComponents = standardized
                .deletingLastPathComponent()
                .resolvingSymlinksInPath()
                .pathComponents
            if matches(parentComponents: parentComponents) {
                return true
            }
            let resolvedParentComponents = standardized
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .pathComponents
            if resolvedParentComponents != parentComponents,
               matches(parentComponents: resolvedParentComponents) {
                return true
            }
            let rawParentComponents = standardized
                .deletingLastPathComponent()
                .pathComponents
            if rawParentComponents != parentComponents,
               rawParentComponents != resolvedParentComponents,
               matches(parentComponents: rawParentComponents) {
                return true
            }
            return false
        }

        private func matches(parentComponents: [String]) -> Bool {
            for entry in entries {
                switch entry.scope {
                case .children:
                    if parentComponents == entry.components {
                        return true
                    }
                case .subtree:
                    if parentComponents.starts(with: entry.components) {
                        return true
                    }
                }
            }
            return false
        }
    }

    func makeFileMatcher() -> FileMatcher {
        FileMatcher(changes: self)
    }

    func matches(fileURL: URL) -> Bool {
        makeFileMatcher().matches(fileURL: fileURL)
    }

    mutating func merge(_ other: DirectoryChanges) {
        switch (self, other) {
        case (.allRoots, _), (_, .allRoots):
            self = .allRoots
        case (.directories(var existing), .directories(let incoming)):
            for (path, scope) in incoming {
                if existing[path] != .subtree {
                    existing[path] = scope
                }
            }
            self = .directories(existing)
        }
    }
}

struct DirectoryScanResult: Sendable {
    let snapshots: [URL: [DirectoryEntrySnapshot]]
    let orderedURLs: [URL]
}

actor DirectoryScannerActor {
    private let testDelay: Duration?
    private let scanObserver: (@Sendable (Bool) -> Void)?
    private let readEntries: @Sendable (URL) throws -> [DirectoryEntrySnapshot]

    init(
        testDelay: Duration? = nil,
        scanObserver: (@Sendable (Bool) -> Void)? = nil,
        readEntries: @escaping @Sendable (URL) throws -> [DirectoryEntrySnapshot] = {
            try DirectoryScannerActor.readEntries(of: $0, fileManager: .default)
        }
    ) {
        self.testDelay = testDelay
        self.scanObserver = scanObserver
        self.readEntries = readEntries
    }

    nonisolated static func readEntries(
        of url: URL,
        fileManager: FileManager = .default
    ) throws -> [DirectoryEntrySnapshot] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        )
        return try urls.map { childURL in
            let values = try childURL.resourceValues(forKeys: Set(keys))
            let followsAsDirectory = values.isDirectory == true && values.isSymbolicLink != true
            return DirectoryEntrySnapshot(url: childURL, isDirectory: followsAsDirectory)
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    func readChildren(of url: URL) async throws -> [DirectoryEntrySnapshot] {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()
        let reader = readEntries
        return try autoreleasepool {
            try reader(url)
        }
    }

    func scan(
        changes: DirectoryChanges,
        roots: [LoadedDirectoryDescriptor],
        watchedRootURLs: [URL]
    ) async throws -> DirectoryScanResult {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        notifyObserver()

        let targets = autoreleasepool {
            resolveTargets(changes: changes, roots: roots, watchedRootURLs: watchedRootURLs)
        }
        var snapshots: [URL: [DirectoryEntrySnapshot]] = [:]
        var orderedURLs: [URL] = []

        let sortedTargets = targets.values.sorted { lhs, rhs in
            lhs.descriptor.url.pathComponents.count < rhs.descriptor.url.pathComponents.count
        }
        for target in sortedTargets {
            try Task.checkCancellation()
            try scanDescriptor(
                target.descriptor,
                recursively: target.scope == .subtree,
                snapshots: &snapshots,
                orderedURLs: &orderedURLs
            )
        }

        return DirectoryScanResult(snapshots: snapshots, orderedURLs: orderedURLs)
    }

    private struct ScanTarget {
        let descriptor: LoadedDirectoryDescriptor
        var scope: DirectoryChanges.Scope
    }

    private func notifyObserver() {
        scanObserver?(Self.isRunningOnMainThread())
    }

    private nonisolated static func isRunningOnMainThread() -> Bool {
        Thread.isMainThread
    }

    private func resolveTargets(
        changes: DirectoryChanges,
        roots: [LoadedDirectoryDescriptor],
        watchedRootURLs: [URL]
    ) -> [URL: ScanTarget] {
        var targets: [URL: ScanTarget] = [:]
        switch changes {
        case .allRoots:
            for root in roots {
                targets[root.url] = ScanTarget(descriptor: root, scope: .subtree)
            }
        case .directories(let directories):
            let resolvedRoots: [(LoadedDirectoryDescriptor, [String])] = zip(roots, watchedRootURLs).map { root, watchedURL in
                (root, watchedURL.resolvingSymlinksInPath().pathComponents)
            }
            for (path, scope) in directories {
                let components = URL(fileURLWithPath: path, isDirectory: true)
                    .resolvingSymlinksInPath().pathComponents
                for (root, rootPath) in resolvedRoots {
                    if components.starts(with: rootPath),
                       let descriptor = Self.loadedDescriptor(in: root, relativePath: components.dropFirst(rootPath.count)) {
                        if let existing = targets[descriptor.url] {
                            if existing.scope != .subtree && scope == .subtree {
                                targets[descriptor.url] = ScanTarget(descriptor: descriptor, scope: .subtree)
                            }
                        } else {
                            targets[descriptor.url] = ScanTarget(descriptor: descriptor, scope: scope)
                        }
                    } else if scope == .subtree, rootPath.starts(with: components) {
                        targets[root.url] = ScanTarget(descriptor: root, scope: .subtree)
                    }
                }
            }
        }
        return targets
    }

    private static func loadedDescriptor(
        in root: LoadedDirectoryDescriptor,
        relativePath: ArraySlice<String>
    ) -> LoadedDirectoryDescriptor? {
        var current = root
        for component in relativePath {
            guard let child = current.loadedChildren.first(where: { $0.url.lastPathComponent == component }) else {
                return nil
            }
            current = child
        }
        return current
    }

    private func scanDescriptor(
        _ descriptor: LoadedDirectoryDescriptor,
        recursively: Bool,
        snapshots: inout [URL: [DirectoryEntrySnapshot]],
        orderedURLs: inout [URL]
    ) throws {
        guard descriptor.isLoaded else { return }
        try Task.checkCancellation()
        if snapshots[descriptor.url] == nil {
            let reader = readEntries
            guard let entries = autoreleasepool(invoking: { try? reader(descriptor.url) }) else {
                return
            }
            snapshots[descriptor.url] = entries
            orderedURLs.append(descriptor.url)
        }

        guard recursively, let entries = snapshots[descriptor.url] else { return }
        let loadedByPath = Dictionary(uniqueKeysWithValues: descriptor.loadedChildren.map { ($0.url.path, $0) })
        for entry in entries where entry.isDirectory {
            if let childDescriptor = loadedByPath[entry.url.path] {
                try scanDescriptor(
                    childDescriptor,
                    recursively: true,
                    snapshots: &snapshots,
                    orderedURLs: &orderedURLs
                )
            }
        }
    }
}
