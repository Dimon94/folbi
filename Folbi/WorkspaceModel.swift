import AppKit
import Combine
import CoreServices
import Darwin
import Foundation

enum FolbiError: Error, Equatable, LocalizedError {
    case fileTooLarge(maximumBytes: Int)
    case invalidItemName
    case itemAlreadyExists
    case invalidRootFolder(URL)
    case overlappingRootFolder(URL)
    case missingFolder(URL)
    case notRegularFile
    case notUTF8
    case restorePathOccupied(URL)
    case trashedItemMissing(String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let maximumBytes):
            return "文件超过 \(ByteCountFormatter.string(fromByteCount: Int64(maximumBytes), countStyle: .file)) 上限。"
        case .invalidItemName:
            return "名称不能为空、不能是 . 或 ..，也不能包含路径分隔符。"
        case .itemAlreadyExists:
            return "同名文件或文件夹已经存在。"
        case .invalidRootFolder(let url):
            return "“\(url.path)”不是可用的文件夹。请选择一个存在的文件夹。"
        case .overlappingRootFolder(let url):
            return "所选文件夹与侧边栏中的“\(url.path)”互相包含。请选择一个独立的文件夹。"
        case .missingFolder(let url):
            return "文件夹“\(url.path)”已不存在。请从侧边栏移除它，或重新添加。"
        case .notRegularFile:
            return "首版只支持普通文本文件。"
        case .notUTF8:
            return "文件不是 UTF-8 文本，首版无法打开。"
        case .restorePathOccupied(let url):
            return "原路径“\(url.lastPathComponent)”已被占用，无法恢复。"
        case .trashedItemMissing(let name):
            return "废纸篓中已找不到“\(name)”，可能已被清倒或移走。"
        }
    }
}

enum MultiRootOpenChoice: Equatable {
    case replaceAll
    case addToSidebar
    case cancel
}

enum DocumentIO {
    static let maximumDocumentBytes = 5 * 1_024 * 1_024

    static func readUTF8Text(at url: URL, maximumBytes: Int = maximumDocumentBytes) throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw FolbiError.notRegularFile
        }
        guard (values.fileSize ?? 0) <= maximumBytes else {
            throw FolbiError.fileTooLarge(maximumBytes: maximumBytes)
        }

        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let text = String(data: data, encoding: .utf8) else {
            throw FolbiError.notUTF8
        }
        return text
    }

    static func validateNewItemName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.unicodeScalars.contains("\0") else {
            throw FolbiError.invalidItemName
        }
    }
}

struct FileFingerprint: Equatable, Sendable {
    let modificationDate: Date?
    let fileSize: Int?
    let fileNumber: UInt64?

    init(url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        modificationDate = attributes[.modificationDate] as? Date
        fileSize = (attributes[.size] as? NSNumber)?.intValue
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

final class FileNode: NSObject {
    let url: URL
    let isDirectory: Bool
    private(set) var children: [FileNode]?

    var name: String {
        url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    init(url: URL, isDirectory: Bool) {
        self.url = url.standardizedFileURL
        self.isDirectory = isDirectory
    }

    func loadChildren(fileManager: FileManager = .default) throws -> [FileNode] {
        guard isDirectory else { return [] }
        if let children { return children }

        let entries = try DirectoryScannerActor.readEntries(of: url, fileManager: fileManager)
        let loaded = entries.map { FileNode(url: $0.url, isDirectory: $0.isDirectory) }
        children = loaded
        return loaded
    }

    func applyChildrenSnapshot(_ snapshots: [DirectoryEntrySnapshot]) -> Bool {
        guard let existingChildren = children else { return false }
        let existingByPath = Dictionary(uniqueKeysWithValues: existingChildren.map { ($0.url.path, $0) })
        let latestChildren = snapshots.map { snapshot in
            if let existing = existingByPath[snapshot.url.path], existing.isDirectory == snapshot.isDirectory {
                return existing
            }
            return FileNode(url: snapshot.url, isDirectory: snapshot.isDirectory)
        }
        let changed = existingChildren != latestChildren
        if changed {
            children = latestChildren
        }
        return changed
    }

    func setLoadedChildren(_ snapshots: [DirectoryEntrySnapshot]) -> Bool {
        if children != nil {
            return applyChildrenSnapshot(snapshots)
        }
        children = snapshots.map { FileNode(url: $0.url, isDirectory: $0.isDirectory) }
        return true
    }

    func invalidateChildren() {
        children = nil
    }

    func loadedNode(at targetURL: URL) -> FileNode? {
        let base = url.pathComponents
        let target = targetURL.standardizedFileURL.pathComponents
        guard target.starts(with: base) else { return nil }
        return loadedNode(relativePath: target.dropFirst(base.count))
    }

    func loadedNode(relativePath: ArraySlice<String>) -> FileNode? {
        var node = self
        for component in relativePath {
            guard let child = node.children?.first(where: { $0.name == component }) else { return nil }
            node = child
        }
        return node
    }

    func loadedDirectoryDescriptor(including loadingIDs: Set<ObjectIdentifier>) -> LoadedDirectoryDescriptor {
        let isLoaded = children != nil || loadingIDs.contains(ObjectIdentifier(self))
        let loadedChildren = (children ?? []).compactMap { child -> LoadedDirectoryDescriptor? in
            guard child.isDirectory,
                  child.children != nil || loadingIDs.contains(ObjectIdentifier(child)) else {
                return nil
            }
            return child.loadedDirectoryDescriptor(including: loadingIDs)
        }
        return LoadedDirectoryDescriptor(url: url, isLoaded: isLoaded, loadedChildren: loadedChildren)
    }

    static func readEntrySnapshots(of url: URL, fileManager: FileManager = .default) throws -> [DirectoryEntrySnapshot] {
        try DirectoryScannerActor.readEntries(of: url, fileManager: fileManager)
    }
}

struct TrashedItemRecord: Equatable, Identifiable {
    let id: UUID
    let originalURL: URL
    let trashedURL: URL
    let rootURL: URL
    let isDirectory: Bool
    let itemName: String
    let hadDirtyDocument: Bool
    let restoredDocumentURL: URL?
    let restoredText: String?
}

struct TreeUpdate: Equatable {
    enum Kind: Equatable {
        case fullReload
        case reloadNodes([FileNode])
    }

    let revision: Int
    let kind: Kind
}

@propertyWrapper
struct UnobservedPublished<Value> {
    private let subject: CurrentValueSubject<Value, Never>
    let projectedValue: AnyPublisher<Value, Never>

    init(wrappedValue: Value) {
        let subject = CurrentValueSubject<Value, Never>(wrappedValue)
        self.subject = subject
        self.projectedValue = subject.eraseToAnyPublisher()
    }

    var wrappedValue: Value {
        get { subject.value }
        nonmutating set { subject.send(newValue) }
    }
}

enum AbandonDocumentDecision: Sendable {
    case save
    case discard
    case cancel
}

enum ExternalConflictDecision: Sendable {
    case overwrite
    case reload
    case cancel
}

@MainActor
final class WorkspaceModel: ObservableObject {
    static let shared = WorkspaceModel()

    @Published private(set) var roots: [FileNode] = []
    @Published private(set) var recentFolders: RecentFolderList
    @Published private(set) var gitHistory: GitHistoryModel?
    @Published private(set) var treeRevision = 0
    @Published private(set) var treeUpdate = TreeUpdate(revision: 0, kind: .fullReload)
    @Published var treeSelectionURL: URL? {
        didSet {
            refreshGitHistory(previousRootURL: activeRootURL(for: oldValue))
        }
    }
    @Published private(set) var currentContent: WorkspaceContent?
    @Published private(set) var documentRevision = 0
    private(set) var documentEditorKind: DocumentEditorKind = .source
    @Published private(set) var previewRevision = 0
    @Published private(set) var isDirty = false
    @Published private(set) var hasExternalConflict = false
    @Published private(set) var automaticSaveError: String?
    @Published private(set) var pendingTrashUndo: TrashedItemRecord?
    @Published private(set) var indexedFiles: [IndexedWorkspaceFile] = []
    @Published private(set) var isIndexingFiles = false
    @Published private(set) var recentlyOpenedFileURLs: [URL] = []
    @Published private(set) var pendingEditorNavigation: EditorNavigationTarget?
    @Published var selectedTheme = EditorThemeName.default
    @UnobservedPublished var text = "" {
        didSet {
            guard !isApplyingDiskContent else { return }
            let nextDirty = text.utf8.count != savedText.utf8.count || text != savedText
            if isDirty != nextDirty {
                isDirty = nextDirty
            }
            if !nextDirty, automaticSaveError != nil {
                automaticSaveError = nil
            }
            scheduleAutomaticSave()
        }
    }

    var documentURL: URL? {
        guard case .document(let url) = currentContent else { return nil }
        return url
    }

    var hasUnresolvedDocumentChanges: Bool {
        isDirty || hasExternalConflict
    }

    var canSave: Bool {
        documentURL != nil && hasUnresolvedDocumentChanges
    }

    var previewURL: URL? {
        guard case .readOnlyPreview(let url, _) = currentContent else { return nil }
        return url
    }

    var documentDisplayName: String {
        documentURL?.lastPathComponent ?? "未选择文件"
    }

    var hasActiveWrite: Bool {
        inFlightWriteTask != nil
    }

    var canModifySelectedTreeItem: Bool {
        guard let selectedURL = treeSelectionURL else { return false }
        return isModifiableItem(at: selectedURL)
    }

    func isModifiableItem(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let standardized = url.standardizedFileURL
        guard let root = root(containing: standardized) else { return false }
        return root.url != standardized
    }

    func canModifyItem(at url: URL) -> Bool {
        isModifiableItem(at: url)
    }

    let sidebarUndoManager = UndoManager()
    private var savedText = ""
    private var fingerprint: FileFingerprint?
    private var previewFingerprint: FileFingerprint?
    private var pendingAutomaticSave: Task<Void, Never>?
    private var inFlightWriteTask: Task<Void, Never>?
    private var pendingLoadTask: Task<DocumentLoadResult, Error>?
    private var trashUndoDismissTask: Task<Void, Never>?
    private var consumedTrashUndoIDs: Set<UUID> = []
    private var topUndoTrashRecordID: UUID?
    private var lastRestoredTrashUndoID: UUID?
    private var undoTrashPresentsErrorOverride: Bool?
    private var lastTrashRestoreReopenTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var gitHistoryGeneration: UInt64 = 0
    private var gitHistoryTask: Task<Void, Never>?
    private var isApplyingDiskContent = false
    private var hasAttemptedLaunchRestoration = false
    private var treeUpdateHistory: [TreeUpdate] = []
    private let maxTreeUpdateHistory = 64
    private var rootGeneration: UInt64 = 0
    private var refreshGeneration: UInt64 = 0
    private var childLoadToken: UInt64 = 0
    private var activeTreeRefreshTask: Task<Void, Never>?
    private var activeTreeRefreshIsAllRoots = false
    private var pendingDirectoryChanges: DirectoryChanges?
    private var fileIndexGeneration: UInt64 = 0
    private var activeFileIndexTask: Task<Void, Never>?
    private var activeFileIndexIsAllRoots = false
    private var pendingFileIndexChanges: DirectoryChanges?
    private var loadingNodeTasks: [ObjectIdentifier: (token: UInt64, task: Task<Void, Never>)] = [:]
    private let recentFoldersStore: RecentFoldersStore
    private let documentIO: DocumentIOActor
    private let directoryScanner: DirectoryScannerActor
    private let fileIndex: WorkspaceFileIndexActor
    private let gitRepositoryReader: GitRepositoryReader
    private let trashItemHandler: (URL) throws -> URL?
    private let trashUndoDuration: Duration
    private let errorPresenter: @MainActor (Error, String) -> Void
    private let multiRootOpenConfirmer: @MainActor (URL, Int) -> MultiRootOpenChoice
    private let abandonDocumentPrompt: @MainActor (String) -> AbandonDocumentDecision
    private let externalConflictPrompt: @MainActor () -> ExternalConflictDecision
    private let watcher = FSEventsWatcher()

    init(
        recentFoldersStore: RecentFoldersStore = RecentFoldersStore(),
        documentIODelay: Duration? = nil,
        directoryScannerDelay: Duration? = nil,
        directoryScanDelay: Duration? = nil,
        directoryScanObserver: (@Sendable (Bool) -> Void)? = nil,
        directoryEntryReader: @escaping @Sendable (URL) throws -> [DirectoryEntrySnapshot] = {
            try FileNode.readEntrySnapshots(of: $0, fileManager: .default)
        },
        fileIndexDelay: Duration? = nil,
        fileIndexObserver: (@Sendable (Bool) -> Void)? = nil,
        gitRepositoryReader: GitRepositoryReader = GitRepositoryReader(),
        trashItemHandler: @escaping (URL) throws -> URL? = { url in
            try WorkspaceModel.moveItemToTrash(at: url)
        },
        trashUndoDuration: Duration = .seconds(5),
        errorPresenter: @escaping @MainActor (Error, String) -> Void = WorkspaceModel.defaultPresentError,
        multiRootOpenConfirmer: @escaping @MainActor (URL, Int) -> MultiRootOpenChoice = WorkspaceModel.defaultConfirmMultiRootOpen,
        abandonDocumentPrompt: (@MainActor (String) -> AbandonDocumentDecision)? = nil,
        externalConflictPrompt: (@MainActor () -> ExternalConflictDecision)? = nil
    ) {
        self.recentFoldersStore = recentFoldersStore
        self.documentIO = DocumentIOActor(testDelay: documentIODelay)
        self.directoryScanner = DirectoryScannerActor(
            testDelay: directoryScannerDelay ?? directoryScanDelay,
            scanObserver: directoryScanObserver,
            readEntries: directoryEntryReader
        )
        self.fileIndex = WorkspaceFileIndexActor(
            testDelay: fileIndexDelay,
            scanObserver: fileIndexObserver
        )
        self.gitRepositoryReader = gitRepositoryReader
        self.trashItemHandler = trashItemHandler
        self.trashUndoDuration = trashUndoDuration
        self.errorPresenter = errorPresenter
        self.multiRootOpenConfirmer = multiRootOpenConfirmer
        self.abandonDocumentPrompt = abandonDocumentPrompt ?? Self.presentAbandonDocumentAlert
        self.externalConflictPrompt = externalConflictPrompt ?? Self.presentExternalConflictAlert
        sidebarUndoManager.groupsByEvent = false
        recentFolders = recentFoldersStore.load()
    }

    func chooseFolder() {
        guard let url = chooseDirectory(title: "选择根文件夹", prompt: "打开") else { return }
        Task {
            await openInteractiveFolder(url)
        }
    }

    @discardableResult
    func openInteractiveFolder(_ url: URL, presentsError: Bool = true) async -> Bool {
        if roots.count > 1 {
            switch multiRootOpenConfirmer(url, roots.count) {
            case .replaceAll:
                return await openRootFolder(url, presentsError: presentsError)
            case .addToSidebar:
                return addRootFolder(url, presentsError: presentsError)
            case .cancel:
                return false
            }
        }
        return await openRootFolder(url, presentsError: presentsError)
    }

    private func chooseDirectory(title: String, prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// IN: URL 可指向候选根文件夹；调用前由本方法统一处理未保存修改确认。
    /// OUT: 成功时切换根文件夹，并在唯一写入点记录最近文件夹；返回 true。
    /// PARAM: presentsError 为 false 时只抑制无效目录弹框，供启动恢复静默失败使用。
    /// FAIL: 用户取消或目标不是目录时返回 false，且不改变最近文件夹。
    @discardableResult
    func openRootFolder(_ url: URL, presentsError: Bool = true) async -> Bool {
        guard await confirmCanAbandonCurrentDocument() else { return false }
        guard Self.isExistingDirectory(url) else {
            if presentsError {
                presentError(FolbiError.invalidRootFolder(url), title: "无法打开文件夹")
            }
            return false
        }

        let root = FileNode(url: url, isDirectory: true)
        clearPendingTrashUndo()
        resetSidebarUndoHistory()
        replaceRoots(with: [root])
        treeSelectionURL = root.url
        resetContent()
        recordRecentFolder(root.url)
        await preloadChildren(for: root)
        return true
    }

    @discardableResult
    func addRootFolder(_ url: URL, presentsError: Bool = true) -> Bool {
        guard url.isFileURL, Self.isExistingDirectory(url) else {
            if presentsError {
                presentError(FolbiError.invalidRootFolder(url), title: "无法添加文件夹")
            }
            return false
        }

        let root = FileNode(url: url.resolvingSymlinksInPath(), isDirectory: true)
        let components = root.url.pathComponents
        for existingRoot in roots {
            let existingComponents = existingRoot.url.resolvingSymlinksInPath().pathComponents
            if components == existingComponents {
                treeSelectionURL = existingRoot.url
                return false
            }
            if components.starts(with: existingComponents) || existingComponents.starts(with: components) {
                if presentsError {
                    presentError(FolbiError.overlappingRootFolder(existingRoot.url), title: "无法添加文件夹")
                }
                return false
            }
        }

        replaceRoots(with: roots + [root])
        treeSelectionURL = root.url
        recordRecentFolder(root.url)
        loadChildrenIfNeeded(for: root, presentsError: false)
        return true
    }

    func chooseFolderToAdd() {
        guard let url = chooseDirectory(title: "添加文件夹到侧边栏", prompt: "添加") else { return }
        addRootFolder(url)
    }

    @discardableResult
    func removeRootFolder(_ url: URL) async -> Bool {
        let rootURL = url.standardizedFileURL
        guard roots.contains(where: { $0.url == rootURL }) else { return false }

        let rootComponents = rootURL.pathComponents
        if currentContent?.url.pathComponents.starts(with: rootComponents) == true {
            guard await confirmCanAbandonCurrentDocument() else { return false }
            resetContent()
        }

        guard let rootIndex = roots.firstIndex(where: { $0.url == rootURL }) else { return false }
        if pendingTrashUndo?.rootURL == rootURL {
            clearPendingTrashUndo()
        }
        resetSidebarUndoHistory()
        if treeSelectionURL?.pathComponents.starts(with: rootComponents) == true {
            treeSelectionURL = nil
        }
        var remainingRoots = roots
        remainingRoots.remove(at: rootIndex)
        replaceRoots(with: remainingRoots)
        return true
    }

    func isRootFolder(_ url: URL) -> Bool {
        let target = url.standardizedFileURL
        return roots.contains { $0.url == target }
    }

    func root(containing url: URL) -> FileNode? {
        guard url.isFileURL else { return nil }
        let components = url.standardizedFileURL.pathComponents
        return roots.first { components.starts(with: $0.url.pathComponents) }
    }

    private func activeRootURL(for selection: URL?) -> URL? {
        selection.flatMap { root(containing: $0) }?.url ?? roots.first?.url
    }

    func waitForGitHistoryRefresh() async {
        await gitHistoryTask?.value
    }

    private func refreshGitHistory(previousRootURL: URL?) {
        let rootURL = activeRootURL(for: treeSelectionURL)
        guard rootURL != previousRootURL else { return }
        gitHistoryGeneration &+= 1
        gitHistoryTask?.cancel()
        gitHistoryTask = nil
        gitHistory?.cancelPendingTasks()
        gitHistory = nil

        guard let rootURL else { return }
        let generation = gitHistoryGeneration
        let reader = gitRepositoryReader

        gitHistoryTask = Task { [weak self] in
            let repositoryURL = await reader.repositoryTopLevel(of: rootURL)
            guard let self,
                  !Task.isCancelled,
                  self.gitHistoryGeneration == generation,
                  self.activeRootURL(for: self.treeSelectionURL) == rootURL else { return }
            self.gitHistoryTask = nil
            self.gitHistory = repositoryURL.flatMap {
                GitHistoryModel(repositoryURL: $0, reader: reader)
            }
        }
    }

    private func replaceRoots(with newRoots: [FileNode]) {
        let previousRootURL = activeRootURL(for: treeSelectionURL)
        rootGeneration &+= 1
        cancelTreeTasks()
        roots = newRoots
        let rootURLs = newRoots.map(\.url)
        recentFoldersStore.saveRootFolderPaths(rootURLs.map(\.path))
        refreshGitHistory(previousRootURL: previousRootURL)
        publishTreeUpdate(.fullReload)
        let watchedURLs = rootURLs.map { $0.resolvingSymlinksInPath() }
        let generation = rootGeneration
        watcher.start(rootURLs: watchedURLs) { [weak self] changes in
            guard let self, self.rootGeneration == generation else { return }
            self.handleFileSystemChange(changes, watchedURLs: watchedURLs)
        }
        rebuildFileIndex(for: rootURLs)
    }

    func treeUpdateKind(since lastRevision: Int) -> TreeUpdate.Kind? {
        guard lastRevision != treeRevision else { return nil }
        guard lastRevision >= 0,
              let oldest = treeUpdateHistory.first,
              lastRevision >= oldest.revision - 1 else {
            return .fullReload
        }

        var mergedNodes: [FileNode] = []
        var seen = Set<ObjectIdentifier>()
        for update in treeUpdateHistory where update.revision > lastRevision {
            switch update.kind {
            case .fullReload:
                return .fullReload
            case .reloadNodes(let nodes):
                for node in nodes {
                    if seen.insert(ObjectIdentifier(node)).inserted {
                        mergedNodes.append(node)
                    }
                }
            }
        }
        return mergedNodes.isEmpty ? nil : .reloadNodes(mergedNodes)
    }

    func isNodeAttached(_ target: FileNode) -> Bool {
        for root in roots {
            if root === target {
                return true
            }
            let base = root.url.pathComponents
            let targetComponents = target.url.pathComponents
            guard targetComponents.starts(with: base) else { continue }
            if root.loadedNode(relativePath: targetComponents.dropFirst(base.count)) === target {
                return true
            }
        }
        return false
    }

    func loadChildrenIfNeeded(for node: FileNode, presentsError: Bool = true) {
        guard node.isDirectory, node.children == nil else { return }
        let nodeID = ObjectIdentifier(node)
        guard loadingNodeTasks[nodeID] == nil else { return }
        startChildLoad(for: node, presentsError: presentsError)
    }

    func reloadChildren(for node: FileNode, presentsError: Bool = true) {
        guard node.isDirectory else { return }
        let nodeID = ObjectIdentifier(node)
        loadingNodeTasks[nodeID]?.task.cancel()
        loadingNodeTasks[nodeID] = nil
        startChildLoad(for: node, presentsError: presentsError)
    }

    func waitForTreeWork() async {
        while activeTreeRefreshTask != nil || !loadingNodeTasks.isEmpty {
            if let refreshTask = activeTreeRefreshTask {
                await refreshTask.value
            }
            let loadTasks = loadingNodeTasks.values.map(\.task)
            for task in loadTasks {
                await task.value
            }
        }
    }

    private func preloadChildren(for root: FileNode) async {
        let generation = rootGeneration
        guard let entries = try? await directoryScanner.readChildren(of: root.url) else { return }
        guard !Task.isCancelled, rootGeneration == generation, isNodeAttached(root) else { return }
        if root.setLoadedChildren(entries) {
            publishTreeUpdate(.reloadNodes([root]))
        }
    }

    private func startChildLoad(for node: FileNode, presentsError: Bool) {
        let nodeID = ObjectIdentifier(node)
        let generation = rootGeneration
        childLoadToken &+= 1
        let token = childLoadToken
        let url = node.url
        let scanner = directoryScanner
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.loadingNodeTasks[nodeID]?.token == token {
                    self.loadingNodeTasks[nodeID] = nil
                }
            }
            do {
                let entries = try await scanner.readChildren(of: url)
                guard !Task.isCancelled,
                      let self,
                      self.rootGeneration == generation,
                      self.loadingNodeTasks[nodeID]?.token == token,
                      self.isNodeAttached(node) else {
                    return
                }
                if node.setLoadedChildren(entries) {
                    self.publishTreeUpdate(.reloadNodes([node]))
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.rootGeneration == generation,
                      self.loadingNodeTasks[nodeID]?.token == token else {
                    return
                }
                if presentsError {
                    self.presentError(error, title: "无法读取文件夹")
                }
            }
        }
        loadingNodeTasks[nodeID] = (token: token, task: task)
    }

    private func cancelTreeTasks() {
        refreshGeneration &+= 1
        activeTreeRefreshTask?.cancel()
        activeTreeRefreshTask = nil
        activeTreeRefreshIsAllRoots = false
        pendingDirectoryChanges = nil
        cancelFileIndexTasks()
        for entry in loadingNodeTasks.values {
            entry.task.cancel()
        }
        loadingNodeTasks.removeAll()
    }

    private func publishTreeUpdate(_ kind: TreeUpdate.Kind) {
        treeRevision += 1
        let update = TreeUpdate(revision: treeRevision, kind: kind)
        switch kind {
        case .fullReload:
            treeUpdateHistory = [update]
        case .reloadNodes:
            treeUpdateHistory.append(update)
            if treeUpdateHistory.count > maxTreeUpdateHistory {
                treeUpdateHistory.removeFirst(treeUpdateHistory.count - maxTreeUpdateHistory)
            }
        }
        treeUpdate = update
    }

    private func recordRecentFolder(_ url: URL) {
        recentFolders.record(url)
        recentFoldersStore.save(recentFolders)
    }

    func openRecentFolder(at path: String, presentsError: Bool = true) async {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard Self.isExistingDirectory(url) else {
            if presentsError {
                presentError(FolbiError.invalidRootFolder(url), title: "无法打开文件夹")
            }
            recentFolders.remove(url)
            recentFoldersStore.save(recentFolders)
            return
        }
        let opened: Bool
        if roots.isEmpty {
            opened = await openRootFolder(url, presentsError: presentsError)
        } else {
            opened = addRootFolder(url, presentsError: presentsError)
        }
        guard !opened, !Self.isExistingDirectory(url) else { return }
        recentFolders.remove(url)
        recentFoldersStore.save(recentFolders)
    }

    /// OUT: 清空最近文件夹并立即持久化，不弹确认（spec #38 §5）。
    func clearRecentFolders() {
        recentFolders.clear()
        recentFoldersStore.save(recentFolders)
    }

    func restoreRootFoldersAtLaunch() async {
        guard !hasAttemptedLaunchRestoration else { return }
        hasAttemptedLaunchRestoration = true
        guard roots.isEmpty else { return }

        if let paths = recentFoldersStore.loadRootFolderPaths() {
            let restoredRoots = paths.compactMap { path -> FileNode? in
                let url = URL(fileURLWithPath: path, isDirectory: true)
                guard Self.isExistingDirectory(url) else { return nil }
                return FileNode(url: url, isDirectory: true)
            }
            replaceRoots(with: restoredRoots)
            treeSelectionURL = restoredRoots.first?.url
            for root in restoredRoots {
                await preloadChildren(for: root)
            }
            return
        }

        guard let path = recentFolders.paths.first else { return }

        let url = URL(fileURLWithPath: path, isDirectory: true)
        let opened = await openRootFolder(url, presentsError: false)
        guard !opened else { return }
        recentFolders.remove(url)
        recentFoldersStore.save(recentFolders)
    }

    @discardableResult
    func openFile(
        at url: URL,
        targetLine: Int,
        targetColumn: Int = 1,
        targetLength: Int = 0,
        presentsError: Bool = true
    ) async -> Bool {
        let opened = await openFile(at: url, presentsError: presentsError)
        guard opened, documentURL == url.standardizedFileURL else {
            return opened
        }
        pendingEditorNavigation = EditorNavigationTarget(
            fileURL: url,
            line: targetLine,
            column: targetColumn,
            length: targetLength
        )
        return true
    }

    func consumePendingEditorNavigation(id: UUID) {
        if pendingEditorNavigation?.id == id {
            pendingEditorNavigation = nil
        }
    }

    private func recordRecentlyOpenedFile(_ url: URL) {
        let standardized = url.standardizedFileURL
        recentlyOpenedFileURLs.removeAll { $0 == standardized }
        recentlyOpenedFileURLs.insert(standardized, at: 0)
        if recentlyOpenedFileURLs.count > 50 {
            recentlyOpenedFileURLs.removeLast(recentlyOpenedFileURLs.count - 50)
        }
    }

    @discardableResult
    func openFile(at url: URL, presentsError: Bool = true) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        do {
            try validateOpenableFile(at: standardizedURL)
        } catch {
            return await showUnsupportedFile(standardizedURL, error: error, presentsError: presentsError)
        }

        let content = WorkspaceContent(fileURL: standardizedURL)
        switch content {
        case .document(let url):
            let opened = await openValidatedDocument(at: url, presentsError: presentsError)
            if opened {
                recordRecentlyOpenedFile(url)
            }
            return opened
        case .image, .unsupportedFile:
            if currentContent == content {
                cancelPendingLoad()
                treeSelectionURL = content.url
                recordRecentlyOpenedFile(content.url)
                return true
            }
            guard await confirmCanAbandonCurrentDocument() else { return false }
            resetContent(to: content)
            treeSelectionURL = content.url
            recordRecentlyOpenedFile(content.url)
            return true
        case .readOnlyPreview(let previewURL, _):
            if currentContent == content {
                cancelPendingLoad()
                treeSelectionURL = content.url
                reloadActivePreview()
                recordRecentlyOpenedFile(content.url)
                return true
            }
            guard await confirmCanAbandonCurrentDocument() else { return false }
            resetContent(to: content)
            previewFingerprint = try? FileFingerprint(url: previewURL)
            previewRevision += 1
            treeSelectionURL = content.url
            recordRecentlyOpenedFile(content.url)
            return true
        }
    }

    func reloadActivePreview() {
        guard case .readOnlyPreview(let url, _) = currentContent else { return }
        previewFingerprint = try? FileFingerprint(url: url)
        previewRevision += 1
    }

    @discardableResult
    func openDocument(at url: URL, presentsError: Bool = true) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        do {
            try validateOpenableFile(at: standardizedURL)
        } catch {
            return await showUnsupportedFile(standardizedURL, error: error, presentsError: presentsError)
        }
        return await openValidatedDocument(at: standardizedURL, presentsError: presentsError)
    }

    private func openValidatedDocument(at standardizedURL: URL, presentsError: Bool) async -> Bool {
        if standardizedURL == documentURL {
            cancelPendingLoad()
            treeSelectionURL = standardizedURL
            return true
        }
        guard await confirmCanAbandonCurrentDocument() else { return false }

        do {
            let applied = try await loadDocument(at: standardizedURL)
            guard applied else { return false }
            treeSelectionURL = standardizedURL
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard presentsError else { return false }
            resetContent(to: .unsupportedFile(standardizedURL, reason: error.localizedDescription))
            treeSelectionURL = standardizedURL
            return true
        }
    }

    private func showUnsupportedFile(_ url: URL, error: any Error, presentsError: Bool) async -> Bool {
        guard presentsError else { return false }
        guard await confirmCanAbandonCurrentDocument() else { return false }
        resetContent(to: .unsupportedFile(url, reason: error.localizedDescription))
        treeSelectionURL = url
        return true
    }

    private func validateOpenableFile(at standardizedURL: URL) throws {
        guard standardizedURL.isFileURL else {
            throw FolbiError.notRegularFile
        }
        let values: URLResourceValues
        do {
            values = try standardizedURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        } catch {
            throw FolbiError.notRegularFile
        }
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw FolbiError.notRegularFile
        }
        guard !roots.isEmpty else { return }
        let resolvedURL = standardizedURL.resolvingSymlinksInPath().standardizedFileURL
        let isWithinActiveRoot = roots.contains { root in
            let resolvedRoot = root.url.resolvingSymlinksInPath().standardizedFileURL
            return resolvedURL.pathComponents.starts(with: resolvedRoot.pathComponents)
        }
        guard isWithinActiveRoot else {
            throw FolbiError.notRegularFile
        }
    }

    @discardableResult
    func save() async -> Bool {
        cancelAutomaticSave()
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard hasUnresolvedDocumentChanges, let documentURL else { return true }
        if await detectExternalConflict(at: documentURL) {
            switch externalConflictPrompt() {
            case .overwrite:
                break
            case .reload:
                return await reloadDocument(at: documentURL, presentsError: true)
            case .cancel:
                return false
            }
        }

        return await writeCurrentDocument(at: documentURL, presentsError: true)
    }

    @discardableResult
    func overwriteDiskFromBuffer(presentsError: Bool = true) async -> Bool {
        cancelAutomaticSave()
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard let documentURL else { return false }
        return await writeCurrentDocument(at: documentURL, presentsError: presentsError)
    }

    @discardableResult
    func reloadFromDisk(presentsError: Bool = true) async -> Bool {
        cancelAutomaticSave()
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard let documentURL else { return false }
        return await reloadDocument(at: documentURL, presentsError: presentsError)
    }

    func confirmCanAbandonCurrentDocument() async -> Bool {
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        while isDirty, pendingAutomaticSave != nil {
            let saved = await saveAutomatically()
            if !saved { break }
        }
        guard hasUnresolvedDocumentChanges else { return true }

        switch abandonDocumentPrompt(documentDisplayName) {
        case .save:
            return await save()
        case .discard:
            return true
        case .cancel:
            return false
        }
    }

    private func writeCurrentDocument(at url: URL, presentsError: Bool) async -> Bool {
        do {
            try await writeDocument(at: url)
            return true
        } catch {
            if presentsError {
                presentError(error, title: "保存失败")
            }
            return false
        }
    }

    private func reloadDocument(at url: URL, presentsError: Bool) async -> Bool {
        do {
            return try await loadDocument(at: url)
        } catch is CancellationError {
            return false
        } catch {
            if presentsError {
                presentError(error, title: "重新载入失败")
            }
            return false
        }
    }

    private static func presentExternalConflictAlert() -> ExternalConflictDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "磁盘内容已经变化"
        alert.informativeText = "选择覆盖磁盘版本、重新载入磁盘内容，或取消。"
        alert.addButton(withTitle: "覆盖磁盘")
        alert.addButton(withTitle: "重新载入")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .overwrite
        case .alertSecondButtonReturn:
            return .reload
        default:
            return .cancel
        }
    }

    private static func presentAbandonDocumentAlert(documentDisplayName: String) -> AbandonDocumentDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存对“\(documentDisplayName)”的修改吗？"
        alert.informativeText = "不保存会丢失当前修改。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "不保存")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .cancel
        }
    }

    func createItem(isDirectory: Bool, relativeTo itemURL: URL? = nil) {
        guard let selectedURL = itemURL ?? treeSelectionURL ?? roots.first?.url,
              let root = root(containing: selectedURL) else { return }

        let alert = NSAlert()
        alert.messageText = isDirectory ? "新建文件夹" : "新建文件"
        alert.informativeText = "输入名称。"
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        nameField.placeholderString = isDirectory ? "文件夹名称" : "文件名称"
        alert.accessoryView = nameField
        alert.window.initialFirstResponder = nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let parentURL = try directoryForNewItem(from: selectedURL, rootURL: root.url)
            let newURL = try Self.createItem(named: nameField.stringValue, in: parentURL, isDirectory: isDirectory)

            if let parentNode = root.loadedNode(at: parentURL) {
                reloadChildren(for: parentNode)
            }
            if isDirectory {
                treeSelectionURL = newURL
            } else {
                Task {
                    _ = await openFile(at: newURL)
                }
            }
        } catch {
            presentError(error, title: isDirectory ? "无法新建文件夹" : "无法新建文件")
        }
    }

    nonisolated static func createItem(named name: String, in parentURL: URL, isDirectory: Bool) throws -> URL {
        try DocumentIO.validateNewItemName(name)
        let newURL = parentURL.appendingPathComponent(name, isDirectory: isDirectory)
        var info = stat()
        if lstat(newURL.path, &info) == 0 {
            throw FolbiError.itemAlreadyExists
        }
        let lstatError = errno
        if lstatError != ENOENT {
            throw posixError(lstatError)
        }
        if isDirectory {
            do {
                try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: false)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw FolbiError.itemAlreadyExists
            } catch let error as POSIXError where error.code == .EEXIST {
                throw FolbiError.itemAlreadyExists
            }
        } else {
            let fd = open(newURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard fd >= 0 else {
                let errorCode = errno
                if errorCode == EEXIST || errorCode == ELOOP {
                    throw FolbiError.itemAlreadyExists
                }
                throw posixError(errorCode)
            }
            _ = close(fd)
        }
        return newURL
    }

    @discardableResult
    func performRenameItem(at itemURL: URL, to newName: String, presentsError: Bool = true) async -> Bool {
        await renameItem(at: itemURL, to: newName, presentsError: presentsError)
    }

    @discardableResult
    func renameItem(
        at url: URL,
        to newName: String,
        presentsError: Bool = true,
        registerUndo: Bool = true
    ) async -> Bool {
        let oldURL = url.standardizedFileURL
        if let contentURL = currentContent?.url, Self.url(contentURL, isSameOrDescendantOf: oldURL) {
            cancelAutomaticSave()
            if let activeWrite = inFlightWriteTask {
                await activeWrite.value
            }
        }
        guard let outcome = performRenameNow(
            from: oldURL,
            to: newName,
            presentsError: presentsError,
            registerUndo: registerUndo
        ) else {
            return false
        }
        if let documentToLoad = outcome.documentToLoad {
            await loadRenamedDocument(at: documentToLoad, presentsError: presentsError)
        }
        return true
    }

    @discardableResult
    func trashSelectedItem(presentsError: Bool = true) async -> Bool {
        guard let selectedURL = treeSelectionURL, isModifiableItem(at: selectedURL) else {
            return false
        }
        return await trashItem(at: selectedURL, presentsError: presentsError)
    }

    @discardableResult
    func performTrashItem(at itemURL: URL, presentsError: Bool = true) async -> Bool {
        await trashItem(at: itemURL, presentsError: presentsError)
    }

    @discardableResult
    func trashItem(
        at url: URL,
        presentsError: Bool = true,
        registerUndo: Bool = true
    ) async -> Bool {
        let targetURL = url.standardizedFileURL
        guard isModifiableItem(at: targetURL), root(containing: targetURL) != nil else { return false }

        let affectsCurrentContent = currentContent.map { Self.url($0.url, isSameOrDescendantOf: targetURL) } ?? false
        if affectsCurrentContent {
            cancelAutomaticSave()
            guard await confirmCanAbandonCurrentDocument() else { return false }
        }

        return performTrashNow(at: targetURL, presentsError: presentsError, registerUndo: registerUndo)
    }

    @discardableResult
    func undoTrash(_ record: TrashedItemRecord? = nil, presentsError: Bool = true) async -> Bool {
        guard let targetRecord = record ?? pendingTrashUndo else { return false }
        if topUndoTrashRecordID == targetRecord.id, sidebarUndoManager.canUndo {
            lastRestoredTrashUndoID = nil
            lastTrashRestoreReopenTask = nil
            undoTrashPresentsErrorOverride = presentsError
            defer { undoTrashPresentsErrorOverride = nil }
            sidebarUndoManager.undo()
            guard lastRestoredTrashUndoID == targetRecord.id else {
                return false
            }
            if let reopenTask = lastTrashRestoreReopenTask {
                await reopenTask.value
            }
            return true
        }
        guard let restored = restoreTrashedItemNow(targetRecord, presentsError: presentsError) else {
            return false
        }
        await reopenRestoredDocumentIfNeeded(restored)
        return true
    }

    func waitForTrashRestoreReopen() async {
        await lastTrashRestoreReopenTask?.value
    }

    func clearPendingTrashUndo() {
        trashUndoDismissTask?.cancel()
        trashUndoDismissTask = nil
        pendingTrashUndo = nil
    }

    private func resetSidebarUndoHistory() {
        sidebarUndoManager.removeAllActions()
        consumedTrashUndoIDs.removeAll()
        topUndoTrashRecordID = nil
    }

    private func registerSidebarUndo(
        actionName: String,
        _ handler: @escaping @MainActor (WorkspaceModel) -> Void
    ) {
        let openedGroup = sidebarUndoManager.groupingLevel == 0
        if openedGroup {
            sidebarUndoManager.beginUndoGrouping()
        }
        sidebarUndoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                handler(target)
            }
        }
        sidebarUndoManager.setActionName(actionName)
        if openedGroup {
            sidebarUndoManager.endUndoGrouping()
        }
    }

    @discardableResult
    private func performTrashNow(
        at targetURL: URL,
        presentsError: Bool,
        registerUndo: Bool
    ) -> Bool {
        guard isModifiableItem(at: targetURL), let root = root(containing: targetURL) else { return false }

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir)
        let isDirectory = exists && isDir.boolValue

        let affectsCurrentContent = currentContent.map { Self.url($0.url, isSameOrDescendantOf: targetURL) } ?? false
        if affectsCurrentContent {
            cancelAutomaticSave()
        }

        let capturedDirty = affectsCurrentContent && isDirty
        let capturedDocumentURL = affectsCurrentContent ? documentURL : nil
        let capturedText = capturedDirty ? text : nil

        do {
            let resultingURL = try trashItemHandler(targetURL)
            if affectsCurrentContent {
                resetContent()
            }

            let parentURL = targetURL.deletingLastPathComponent().standardizedFileURL
            if let selected = treeSelectionURL, Self.url(selected, isSameOrDescendantOf: targetURL) {
                treeSelectionURL = parentURL
            }
            refreshParentDirectoryNode(at: parentURL, in: root)

            if let trashedURL = resultingURL?.standardizedFileURL {
                let record = TrashedItemRecord(
                    id: UUID(),
                    originalURL: targetURL,
                    trashedURL: trashedURL,
                    rootURL: root.url,
                    isDirectory: isDirectory,
                    itemName: targetURL.lastPathComponent,
                    hadDirtyDocument: capturedDirty,
                    restoredDocumentURL: capturedDocumentURL,
                    restoredText: capturedText
                )
                showTrashUndoBanner(for: record)
                if registerUndo {
                    topUndoTrashRecordID = record.id
                    registerSidebarUndo(actionName: "移到废纸篓") { target in
                        guard !target.consumedTrashUndoIDs.contains(record.id) else { return }
                        let effectivePresentsError = target.undoTrashPresentsErrorOverride ?? presentsError
                        if let restored = target.restoreTrashedItemNow(record, presentsError: effectivePresentsError) {
                            target.lastTrashRestoreReopenTask = Task { @MainActor in
                                await target.reopenRestoredDocumentIfNeeded(restored)
                            }
                        }
                    }
                }
            }
            return true
        } catch {
            if presentsError {
                presentError(error, title: "无法移到废纸篓")
            }
            return false
        }
    }

    private struct RenameOutcome {
        let documentToLoad: URL?
    }

    private func performRenameNow(
        from oldURL: URL,
        to newName: String,
        presentsError: Bool,
        registerUndo: Bool
    ) -> RenameOutcome? {
        guard isModifiableItem(at: oldURL), let root = root(containing: oldURL) else { return nil }

        if oldURL.lastPathComponent == newName {
            return RenameOutcome(documentToLoad: nil)
        }

        let parentURL = oldURL.deletingLastPathComponent().standardizedFileURL
        let newURL: URL
        do {
            try DocumentIO.validateNewItemName(newName)
            let values = try? oldURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true
            newURL = parentURL.appendingPathComponent(newName, isDirectory: isDirectory).standardizedFileURL

            if let contentURL = currentContent?.url, Self.url(contentURL, isSameOrDescendantOf: oldURL) {
                cancelAutomaticSave()
            }

            try Self.moveItem(from: oldURL, to: newURL)
        } catch {
            if presentsError {
                presentError(error, title: "无法重命名")
            }
            return nil
        }

        if let selected = treeSelectionURL,
           let updatedSelection = Self.remappedURL(selected, from: oldURL, to: newURL) {
            treeSelectionURL = updatedSelection
        }

        var documentToLoad: URL?
        if let existingContent = currentContent,
           let remappedContentURL = Self.remappedURL(existingContent.url, from: oldURL, to: newURL) {
            let updatedContent = WorkspaceContent(fileURL: remappedContentURL)
            switch (existingContent, updatedContent) {
            case (.document, .document(let newDocumentURL)):
                currentContent = .document(newDocumentURL)
                fingerprint = try? FileFingerprint(url: newDocumentURL)
                hasExternalConflict = false
                automaticSaveError = nil
                if isDirty {
                    scheduleAutomaticSave()
                }
            case (.document, .image), (.document, .readOnlyPreview), (.document, .unsupportedFile):
                if isDirty {
                    currentContent = .document(remappedContentURL)
                    fingerprint = try? FileFingerprint(url: remappedContentURL)
                    hasExternalConflict = false
                    automaticSaveError = nil
                    scheduleAutomaticSave()
                } else {
                    resetContent(to: updatedContent)
                }
            case (.image, .image), (.image, .readOnlyPreview), (.image, .unsupportedFile),
                 (.readOnlyPreview, .image), (.readOnlyPreview, .readOnlyPreview), (.readOnlyPreview, .unsupportedFile),
                 (.unsupportedFile, .image), (.unsupportedFile, .readOnlyPreview), (.unsupportedFile, .unsupportedFile):
                currentContent = updatedContent
                if case .readOnlyPreview(let url, _) = updatedContent {
                    previewFingerprint = try? FileFingerprint(url: url)
                } else {
                    previewFingerprint = nil
                }
            case (.image, .document(let newDocumentURL)),
                 (.readOnlyPreview, .document(let newDocumentURL)),
                 (.unsupportedFile, .document(let newDocumentURL)):
                documentToLoad = newDocumentURL
            }
        }

        refreshParentDirectoryNode(at: parentURL, in: root)

        if registerUndo {
            clearPendingTrashUndo()
            topUndoTrashRecordID = nil
            let previousName = oldURL.lastPathComponent
            registerSidebarUndo(actionName: "重命名") { target in
                if !target.hasActiveWrite {
                    if let outcome = target.performRenameNow(
                        from: newURL,
                        to: previousName,
                        presentsError: presentsError,
                        registerUndo: true
                    ), let urlToLoad = outcome.documentToLoad {
                        Task { @MainActor in
                            await target.loadRenamedDocument(at: urlToLoad, presentsError: presentsError)
                        }
                    }
                } else {
                    Task { @MainActor in
                        _ = await target.renameItem(
                            at: newURL,
                            to: previousName,
                            presentsError: presentsError,
                            registerUndo: true
                        )
                    }
                }
            }
        }

        return RenameOutcome(documentToLoad: documentToLoad)
    }

    private func loadRenamedDocument(at url: URL, presentsError: Bool) async {
        do {
            _ = try await loadDocument(at: url)
        } catch {
            if presentsError {
                resetContent(to: .unsupportedFile(url, reason: error.localizedDescription))
            } else {
                resetContent()
            }
        }
    }

    private func refreshParentDirectoryNode(at parentURL: URL, in root: FileNode?) {
        if let parentNode = root?.loadedNode(at: parentURL) {
            parentNode.invalidateChildren()
            publishTreeUpdate(.reloadNodes([parentNode]))
        } else {
            publishTreeUpdate(.fullReload)
        }
    }

    private func showTrashUndoBanner(for record: TrashedItemRecord) {
        clearPendingTrashUndo()
        pendingTrashUndo = record
        let recordID = record.id
        let duration = trashUndoDuration
        trashUndoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            if self.pendingTrashUndo?.id == recordID {
                self.clearPendingTrashUndo()
            }
        }
    }

    private func restoreTrashedItemNow(_ record: TrashedItemRecord, presentsError: Bool) -> TrashedItemRecord? {
        if pendingTrashUndo?.id == record.id {
            clearPendingTrashUndo()
        }
        if topUndoTrashRecordID == record.id {
            topUndoTrashRecordID = nil
        }
        guard root(containing: record.originalURL)?.url == record.rootURL,
              consumedTrashUndoIDs.insert(record.id).inserted else { return nil }

        let parentURL = record.originalURL.deletingLastPathComponent().standardizedFileURL
        do {
            var destinationInfo = stat()
            if lstat(record.originalURL.path, &destinationInfo) == 0 {
                throw FolbiError.restorePathOccupied(record.originalURL)
            }
            guard Self.isExistingDirectory(parentURL) else {
                throw FolbiError.missingFolder(parentURL)
            }
            var trashedInfo = stat()
            guard lstat(record.trashedURL.path, &trashedInfo) == 0 else {
                throw FolbiError.trashedItemMissing(record.itemName)
            }

            try FileManager.default.moveItem(at: record.trashedURL, to: record.originalURL)
            refreshParentDirectoryNode(at: parentURL, in: root(containing: record.originalURL))
            treeSelectionURL = record.originalURL
            lastRestoredTrashUndoID = record.id
            if sidebarUndoManager.isUndoing {
                registerSidebarUndo(actionName: "移到废纸篓") { target in
                    let affectsCurrentContent = target.currentContent.map {
                        Self.url($0.url, isSameOrDescendantOf: record.originalURL)
                    } ?? false
                    if affectsCurrentContent && (target.hasUnresolvedDocumentChanges || target.hasActiveWrite) {
                        Task { @MainActor in
                            _ = await target.trashItem(
                                at: record.originalURL,
                                presentsError: presentsError,
                                registerUndo: true
                            )
                        }
                    } else {
                        _ = target.performTrashNow(
                            at: record.originalURL,
                            presentsError: presentsError,
                            registerUndo: true
                        )
                    }
                }
            }
            return record
        } catch {
            if presentsError {
                presentError(error, title: "无法撤销移到废纸篓")
            }
            return nil
        }
    }

    private func reopenRestoredDocumentIfNeeded(_ record: TrashedItemRecord) async {
        guard let restoredDocumentURL = record.restoredDocumentURL,
              Self.url(restoredDocumentURL, isSameOrDescendantOf: record.originalURL) else {
            return
        }
        let opened = await openFile(at: restoredDocumentURL)
        if opened, record.hadDirtyDocument, let restoredText = record.restoredText, documentURL == restoredDocumentURL {
            text = restoredText
        }
    }

    nonisolated static func renameSelectionRange(for name: String, isDirectory: Bool) -> NSRange {
        FilenameStemSelection.range(for: name, isDirectory: isDirectory)
    }

    nonisolated static func moveItem(from sourceURL: URL, to destinationURL: URL) throws {
        var destInfo = stat()
        if lstat(destinationURL.path, &destInfo) == 0 {
            var srcInfo = stat()
            let isSameInode = lstat(sourceURL.path, &srcInfo) == 0
                && srcInfo.st_dev == destInfo.st_dev
                && srcInfo.st_ino == destInfo.st_ino
            if !isSameInode {
                throw FolbiError.itemAlreadyExists
            }
        } else if errno != ENOENT {
            throw posixError(errno)
        }

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw FolbiError.itemAlreadyExists
        } catch let error as POSIXError where error.code == .EEXIST {
            throw FolbiError.itemAlreadyExists
        }
    }

    @discardableResult
    nonisolated static func moveItemToTrash(at url: URL) throws -> URL? {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
        return resultingURL as URL?
    }

    nonisolated static func url(_ candidate: URL, isSameOrDescendantOf ancestor: URL) -> Bool {
        candidate.standardizedFileURL.pathComponents.starts(with: ancestor.standardizedFileURL.pathComponents)
    }

    nonisolated static func remappedURL(_ url: URL, from sourceURL: URL, to destinationURL: URL) -> URL? {
        let standardizedTarget = url.standardizedFileURL
        let targetComponents = standardizedTarget.pathComponents
        let sourceComponents = sourceURL.standardizedFileURL.pathComponents
        guard targetComponents.starts(with: sourceComponents) else { return nil }
        let suffix = Array(targetComponents.dropFirst(sourceComponents.count))
        if suffix.isEmpty {
            return destinationURL.standardizedFileURL
        }
        var result = destinationURL.standardizedFileURL
        for (index, component) in suffix.enumerated() {
            let isLast = index == suffix.count - 1
            let componentIsDirectory = isLast ? standardizedTarget.hasDirectoryPath : true
            result = result.appendingPathComponent(component, isDirectory: componentIsDirectory)
        }
        return result.standardizedFileURL
    }

    private nonisolated static func posixError(_ code: Int32) -> Error {
        if let posixCode = POSIXErrorCode(rawValue: code) {
            return POSIXError(posixCode)
        }
        return CocoaError(.fileWriteUnknown)
    }

    func copyAbsolutePath(_ url: URL) {
        copyToPasteboard(url.path)
    }

    func copyRootRelativePath(_ url: URL) {
        guard let root = root(containing: url) else { return }
        let relativeComponents = url.standardizedFileURL.pathComponents.dropFirst(root.url.pathComponents.count)
        copyToPasteboard(relativeComponents.isEmpty ? "." : relativeComponents.joined(separator: "/"))
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openInDefaultApp(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func presentError(_ error: Error, title: String) {
        errorPresenter(error, title)
    }

    private static func defaultPresentError(_ error: Error, title: String) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.runModal()
    }

    private static func defaultConfirmMultiRootOpen(url: URL, currentRootCount: Int) -> MultiRootOpenChoice {
        let folderName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "当前侧边栏已打开 \(currentRootCount) 个根文件夹"
        alert.informativeText = "要替换为“\(folderName)”，还是将其添加到侧边栏？"
        alert.addButton(withTitle: "替换全部")
        alert.addButton(withTitle: "添加到侧边栏")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .replaceAll
        case .alertSecondButtonReturn:
            return .addToSidebar
        default:
            return .cancel
        }
    }

    /// 失效判定（spec #38 §6）：路径不存在或不再是目录，不区分删除/移动/无权限。
    private static func isExistingDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func scheduleAutomaticSave() {
        cancelAutomaticSave()
        guard isDirty, !hasExternalConflict else { return }

        pendingAutomaticSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.pendingAutomaticSave = nil
            _ = await self.saveAutomatically()
        }
    }

    private func cancelAutomaticSave() {
        pendingAutomaticSave?.cancel()
        pendingAutomaticSave = nil
    }

    private func cancelPendingLoad() {
        loadGeneration &+= 1
        pendingLoadTask?.cancel()
        pendingLoadTask = nil
    }

    private func saveAutomatically() async -> Bool {
        cancelAutomaticSave()
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard isDirty, let url = documentURL, !hasExternalConflict else { return false }
        let textSnapshot = text
        let expectedFingerprint = fingerprint
        let writeTask = Task<Bool, Never> {
            do {
                let result = try await documentIO.writeIfUnchanged(
                    text: textSnapshot,
                    to: url,
                    expectedFingerprint: expectedFingerprint
                )
                switch result {
                case .written(let updatedFingerprint):
                    finishSuccessfulWrite(
                        url: url,
                        textSnapshot: textSnapshot,
                        updatedFingerprint: updatedFingerprint
                    )
                    return true
                case .conflict:
                    if documentURL == url {
                        hasExternalConflict = true
                    }
                    return false
                }
            } catch {
                if documentURL == url {
                    automaticSaveError = error.localizedDescription
                }
                return false
            }
        }
        let trackedTask = Task<Void, Never> {
            _ = await writeTask.value
        }
        inFlightWriteTask = trackedTask
        let succeeded = await writeTask.value
        if inFlightWriteTask == trackedTask {
            inFlightWriteTask = nil
        }
        return succeeded
    }

    private func detectExternalConflict(at url: URL) async -> Bool {
        let currentFingerprint = try? await documentIO.fingerprint(at: url)
        guard documentURL == url else { return false }
        if currentFingerprint != fingerprint {
            hasExternalConflict = true
        }
        return hasExternalConflict
    }

    private func writeDocument(at url: URL) async throws {
        let textSnapshot = text
        let writeTask = Task<Void, Error> {
            let updatedFingerprint = try await documentIO.write(text: textSnapshot, to: url)
            finishSuccessfulWrite(
                url: url,
                textSnapshot: textSnapshot,
                updatedFingerprint: updatedFingerprint
            )
        }
        let trackedTask = Task<Void, Never> {
            _ = try? await writeTask.value
        }
        inFlightWriteTask = trackedTask
        do {
            try await writeTask.value
            if inFlightWriteTask == trackedTask {
                inFlightWriteTask = nil
            }
        } catch {
            if inFlightWriteTask == trackedTask {
                inFlightWriteTask = nil
            }
            throw error
        }
    }

    private func finishSuccessfulWrite(url: URL, textSnapshot: String, updatedFingerprint: FileFingerprint) {
        guard documentURL == url else { return }
        fingerprint = updatedFingerprint
        savedText = textSnapshot
        let nextDirty = text.utf8.count != savedText.utf8.count || text != savedText
        if isDirty != nextDirty {
            isDirty = nextDirty
        }
        hasExternalConflict = false
        automaticSaveError = nil
        if isDirty {
            scheduleAutomaticSave()
        }
    }

    private func loadDocument(at url: URL, requiresCleanMatchingDocument: Bool = false) async throws -> Bool {
        loadGeneration &+= 1
        let generation = loadGeneration
        pendingLoadTask?.cancel()
        let task = Task { [documentIO] in
            try await documentIO.load(at: url)
        }
        pendingLoadTask = task
        let loaded: DocumentLoadResult
        do {
            loaded = try await task.value
        } catch is CancellationError {
            if loadGeneration == generation {
                pendingLoadTask = nil
            }
            return false
        } catch {
            if loadGeneration == generation {
                pendingLoadTask = nil
            }
            guard !Task.isCancelled, loadGeneration == generation else { return false }
            throw error
        }
        if loadGeneration == generation {
            pendingLoadTask = nil
        }
        guard !Task.isCancelled, loadGeneration == generation else { return false }
        if requiresCleanMatchingDocument {
            guard documentURL == url else { return false }
            if isDirty {
                hasExternalConflict = true
                return false
            }
        }
        cancelAutomaticSave()
        documentEditorKind = loaded.editorKind
        if documentURL != url || text != loaded.text {
            documentRevision += 1
        }
        isApplyingDiskContent = true
        text = loaded.text
        isApplyingDiskContent = false
        savedText = loaded.text
        currentContent = .document(url)
        fingerprint = loaded.fingerprint
        isDirty = false
        hasExternalConflict = false
        automaticSaveError = nil
        return true
    }

    private func resetContent(to content: WorkspaceContent? = nil) {
        cancelPendingLoad()
        cancelAutomaticSave()
        isApplyingDiskContent = true
        text = ""
        isApplyingDiskContent = false
        savedText = ""
        currentContent = content
        fingerprint = nil
        previewFingerprint = nil
        isDirty = false
        hasExternalConflict = false
        automaticSaveError = nil
    }

    func directoryForNewItem(from selectedURL: URL, rootURL: URL) throws -> URL {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: selectedURL.path, isDirectory: &isDirectory)
        let parent = exists && isDirectory.boolValue ? selectedURL : selectedURL.deletingLastPathComponent()
        let rootComponents = rootURL.resolvingSymlinksInPath().pathComponents
        guard parent.resolvingSymlinksInPath().pathComponents.starts(with: rootComponents) else {
            throw FolbiError.missingFolder(rootURL)
        }
        return parent
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    func handleFileSystemChange(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        if let documentURL {
            Task { [weak self] in
                await self?.reconcileExternalDocumentChange(at: documentURL)
            }
        } else if let previewURL {
            Task { [weak self] in
                await self?.reconcileExternalPreviewChange(at: previewURL)
            }
        }
        enqueueFileSystemRefresh(changes, watchedURLs: watchedURLs)
        enqueueFileIndexUpdate(changes, watchedURLs: watchedURLs)
    }

    func waitForFileIndexIdle() async {
        while let task = activeFileIndexTask {
            await task.value
        }
    }

    private func cancelFileIndexTasks() {
        fileIndexGeneration &+= 1
        activeFileIndexTask?.cancel()
        activeFileIndexTask = nil
        activeFileIndexIsAllRoots = false
        pendingFileIndexChanges = nil
        isIndexingFiles = false
    }

    private func rebuildFileIndex(for rootURLs: [URL]) {
        cancelFileIndexTasks()
        guard !rootURLs.isEmpty else {
            indexedFiles = []
            recentlyOpenedFileURLs = []
            return
        }

        let generation = rootGeneration
        fileIndexGeneration &+= 1
        let currentIndexGeneration = fileIndexGeneration
        activeFileIndexIsAllRoots = true
        isIndexingFiles = true
        let indexActor = fileIndex

        activeFileIndexTask = Task { @MainActor [weak self] in
            let files = try? await indexActor.rebuild(roots: rootURLs)
            guard let self,
                  !Task.isCancelled,
                  self.rootGeneration == generation,
                  self.fileIndexGeneration == currentIndexGeneration else {
                return
            }
            if let files {
                self.indexedFiles = files
            }
            let pending = self.pendingFileIndexChanges
            self.pendingFileIndexChanges = nil
            self.activeFileIndexTask = nil
            self.activeFileIndexIsAllRoots = false
            if let pending {
                self.startFileIndexUpdate(pending, watchedURLs: rootURLs.map { $0.resolvingSymlinksInPath() })
            } else {
                self.isIndexingFiles = false
            }
        }
    }

    private func enqueueFileIndexUpdate(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        guard !roots.isEmpty else { return }
        if activeFileIndexTask != nil {
            if changes.isAllRoots && !activeFileIndexIsAllRoots {
                fileIndexGeneration &+= 1
                activeFileIndexTask?.cancel()
                activeFileIndexTask = nil
                activeFileIndexIsAllRoots = false
                pendingFileIndexChanges = nil
            } else {
                if pendingFileIndexChanges != nil {
                    pendingFileIndexChanges?.merge(changes)
                } else {
                    pendingFileIndexChanges = changes
                }
                return
            }
        }

        startFileIndexUpdate(changes, watchedURLs: watchedURLs)
    }

    private func startFileIndexUpdate(_ initialChanges: DirectoryChanges, watchedURLs: [URL]) {
        let generation = rootGeneration
        fileIndexGeneration &+= 1
        let currentIndexGeneration = fileIndexGeneration
        activeFileIndexIsAllRoots = initialChanges.isAllRoots
        isIndexingFiles = true
        let indexActor = fileIndex

        activeFileIndexTask = Task { @MainActor [weak self] in
            var nextChanges: DirectoryChanges? = initialChanges
            while let changesToApply = nextChanges {
                guard !Task.isCancelled,
                      let self,
                      self.rootGeneration == generation,
                      self.fileIndexGeneration == currentIndexGeneration else {
                    return
                }
                self.activeFileIndexIsAllRoots = changesToApply.isAllRoots
                let currentRoots = self.roots.map(\.url)
                let updatedFiles = try? await indexActor.applyChanges(
                    changesToApply,
                    roots: currentRoots,
                    watchedRootURLs: watchedURLs
                )
                guard !Task.isCancelled,
                      self.rootGeneration == generation,
                      self.fileIndexGeneration == currentIndexGeneration else {
                    return
                }
                if let updatedFiles {
                    self.indexedFiles = updatedFiles
                }
                nextChanges = self.pendingFileIndexChanges
                self.pendingFileIndexChanges = nil
            }
            guard let self, self.fileIndexGeneration == currentIndexGeneration else { return }
            self.activeFileIndexTask = nil
            self.activeFileIndexIsAllRoots = false
            self.isIndexingFiles = false
        }
    }

    private func reconcileExternalPreviewChange(at url: URL) async {
        guard previewURL == url else { return }
        let currentFingerprint = try? await documentIO.fingerprint(at: url)
        guard previewURL == url else { return }
        if currentFingerprint != previewFingerprint {
            previewFingerprint = currentFingerprint
            previewRevision += 1
        }
    }

    func waitForTreeRefreshIdle() async {
        await waitForTreeWork()
    }

    private func reconcileExternalDocumentChange(at url: URL) async {
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard documentURL == url else { return }
        do {
            let currentFingerprint = try await documentIO.fingerprint(at: url)
            guard documentURL == url else { return }
            guard currentFingerprint != fingerprint else { return }
            if isDirty {
                hasExternalConflict = true
            } else {
                _ = try await loadDocument(at: url, requiresCleanMatchingDocument: true)
            }
        } catch {
            if documentURL == url {
                hasExternalConflict = true
            }
        }
    }

    private func enqueueFileSystemRefresh(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        guard !roots.isEmpty else { return }
        if activeTreeRefreshTask != nil {
            if changes.isAllRoots && !activeTreeRefreshIsAllRoots {
                refreshGeneration &+= 1
                activeTreeRefreshTask?.cancel()
                activeTreeRefreshTask = nil
                activeTreeRefreshIsAllRoots = false
                pendingDirectoryChanges = nil
            } else {
                if pendingDirectoryChanges != nil {
                    pendingDirectoryChanges?.merge(changes)
                } else {
                    pendingDirectoryChanges = changes
                }
                return
            }
        }

        startFileSystemRefresh(changes, watchedURLs: watchedURLs)
    }

    private func startFileSystemRefresh(_ initialChanges: DirectoryChanges, watchedURLs: [URL]) {
        let generation = rootGeneration
        refreshGeneration &+= 1
        let currentRefreshGeneration = refreshGeneration
        activeTreeRefreshIsAllRoots = initialChanges.isAllRoots
        let scanner = directoryScanner

        activeTreeRefreshTask = Task { @MainActor [weak self] in
            var nextChanges: DirectoryChanges? = initialChanges
            while let changesToScan = nextChanges {
                guard !Task.isCancelled,
                      let self,
                      self.rootGeneration == generation,
                      self.refreshGeneration == currentRefreshGeneration else {
                    return
                }
                self.activeTreeRefreshIsAllRoots = changesToScan.isAllRoots
                let loadingIDs = Set(self.loadingNodeTasks.keys)
                let rootDescriptors = self.roots.map { $0.loadedDirectoryDescriptor(including: loadingIDs) }
                let result = try? await scanner.scan(
                    changes: changesToScan,
                    roots: rootDescriptors,
                    watchedRootURLs: watchedURLs
                )
                guard !Task.isCancelled,
                      self.rootGeneration == generation,
                      self.refreshGeneration == currentRefreshGeneration else {
                    return
                }
                if let result {
                    self.applyDirectoryScanResult(result)
                }
                nextChanges = self.pendingDirectoryChanges
                self.pendingDirectoryChanges = nil
            }
            guard let self, self.refreshGeneration == currentRefreshGeneration else { return }
            self.activeTreeRefreshTask = nil
            self.activeTreeRefreshIsAllRoots = false
        }
    }

    private func applyDirectoryScanResult(_ result: DirectoryScanResult) {
        var changedNodes: [FileNode] = []
        var seen = Set<ObjectIdentifier>()

        for directoryURL in result.orderedURLs {
            guard let entries = result.snapshots[directoryURL],
                  let root = root(containing: directoryURL),
                  let node = root.loadedNode(at: directoryURL) else {
                continue
            }
            let nodeID = ObjectIdentifier(node)
            let wasLoading = loadingNodeTasks[nodeID] != nil
            if wasLoading {
                loadingNodeTasks[nodeID]?.task.cancel()
                loadingNodeTasks[nodeID] = nil
            }
            let changed = wasLoading ? node.setLoadedChildren(entries) : node.applyChildrenSnapshot(entries)
            if changed, seen.insert(nodeID).inserted {
                changedNodes.append(node)
            }
        }

        if !changedNodes.isEmpty {
            publishTreeUpdate(.reloadNodes(changedNodes))
        }
    }
}

private final class FSEventsWatcher {
    private var stream: FSEventStreamRef?
    private var handler: ((DirectoryChanges) -> Void)?
    private let queue = DispatchQueue(label: "com.dimon.folbi.fsevents", qos: .utility)

    deinit {
        stop()
    }

    func start(rootURLs: [URL], handler: @escaping (DirectoryChanges) -> Void) {
        stop()
        guard !rootURLs.isEmpty else { return }
        self.handler = handler

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            let changes = autoreleasepool {
                DirectoryChanges(paths: eventPaths, flags: eventFlags, count: count)
            }
            watcher.receive(changes)
        }
        stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            rootURLs.map(\.path) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        )
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        handler = nil
    }

    private func receive(_ changes: DirectoryChanges) {
        DispatchQueue.main.async { [weak self] in
            autoreleasepool {
                self?.handler?(changes)
            }
        }
    }
}

private struct DocumentLoadResult: Sendable {
    let text: String
    let fingerprint: FileFingerprint
    let editorKind: DocumentEditorKind
}

private enum ConditionalWriteResult: Sendable {
    case written(FileFingerprint)
    case conflict
}

private actor DocumentIOActor {
    private let testDelay: Duration?

    init(testDelay: Duration? = nil) {
        self.testDelay = testDelay
    }

    func fingerprint(at url: URL) throws -> FileFingerprint {
        try FileFingerprint(url: url)
    }

    func load(at url: URL, maximumBytes: Int = DocumentIO.maximumDocumentBytes) async throws -> DocumentLoadResult {
        if let testDelay {
            try await Task.sleep(for: testDelay)
        }
        try Task.checkCancellation()
        let loadedFingerprint = try FileFingerprint(url: url)
        let loadedText = try DocumentIO.readUTF8Text(at: url, maximumBytes: maximumBytes)
        try Task.checkCancellation()
        return DocumentLoadResult(
            text: loadedText,
            fingerprint: loadedFingerprint,
            editorKind: DocumentEditorKind(text: loadedText)
        )
    }

    func write(text: String, to url: URL) async throws -> FileFingerprint {
        if let testDelay {
            try? await Task.sleep(for: testDelay)
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        return try FileFingerprint(url: url)
    }

    func writeIfUnchanged(
        text: String,
        to url: URL,
        expectedFingerprint: FileFingerprint?
    ) async throws -> ConditionalWriteResult {
        if let testDelay {
            try? await Task.sleep(for: testDelay)
        }
        let currentFingerprint = try? FileFingerprint(url: url)
        guard currentFingerprint == expectedFingerprint else {
            return .conflict
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        let updatedFingerprint = try FileFingerprint(url: url)
        return .written(updatedFingerprint)
    }
}
