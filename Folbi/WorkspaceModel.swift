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
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let values = try freshURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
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

    static func classifyExternalError(_ error: Error) -> ExternalDocumentState {
        if isMissingFileError(error) {
            return .deletedOrMoved
        }
        if let folbiError = error as? FolbiError {
            return .unreadableOnDisk(reason: folbiError.localizedDescription)
        }
        if isPermissionError(error) {
            return .unreadableOnDisk(reason: "没有权限读取磁盘文件。")
        }
        return .unreadableOnDisk(reason: "磁盘文件无法读取。")
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingFileError(underlying)
        }
        return false
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain &&
            (nsError.code == Int(EACCES) || nsError.code == Int(EPERM)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionError(underlying)
        }
        return false
    }
}

enum ExternalDocumentState: Equatable, Sendable {
    case synced
    case modifiedOnDisk
    case deletedOrMoved
    case unreadableOnDisk(reason: String)

    var hasIssue: Bool {
        self != .synced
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

struct RestoredTabSnapshot: Equatable {
    let url: URL
    let hadDirtyDocument: Bool
    let text: String?
}

struct TrashedItemRecord: Equatable, Identifiable {
    let id: UUID
    let originalURL: URL
    let trashedURL: URL
    let rootURL: URL
    let isDirectory: Bool
    let itemName: String
    let restoredDocumentURL: URL?
    let restoredTabs: [RestoredTabSnapshot]

    init(
        id: UUID,
        originalURL: URL,
        trashedURL: URL,
        rootURL: URL,
        isDirectory: Bool,
        itemName: String,
        restoredDocumentURL: URL?,
        restoredTabs: [RestoredTabSnapshot] = []
    ) {
        self.id = id
        self.originalURL = originalURL
        self.trashedURL = trashedURL
        self.rootURL = rootURL
        self.isDirectory = isDirectory
        self.itemName = itemName
        self.restoredDocumentURL = restoredDocumentURL
        self.restoredTabs = restoredTabs
    }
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
    case reload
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
    let windowID: UUID
    let restoresPersistedRootsAtLaunch: Bool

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
    @Published private(set) var tabs: [WorkspaceTab] = []
    @Published private(set) var primaryTabID: UUID?
    @Published private(set) var splitMode: WorkspaceSplitMode = .single
    @Published private(set) var focusedPane: WorkspacePane = .primary
    @Published var splitOrientation: SplitOrientation = .horizontal {
        didSet {
            if splitOrientation != oldValue {
                scheduleWorkspaceSessionSave()
            }
        }
    }
    @Published private(set) var currentContent: WorkspaceContent?
    @Published private(set) var documentRevision = 0
    private(set) var documentEditorKind: DocumentEditorKind = .source
    @Published private(set) var previewRevision = 0
    @Published private(set) var isDirty = false
    @Published private(set) var externalDocumentState: ExternalDocumentState = .synced
    @Published private(set) var automaticSaveError: String?
    @Published private(set) var pendingTrashUndo: TrashedItemRecord?
    @Published private(set) var indexedFiles: [IndexedWorkspaceFile] = []
    @Published private(set) var isIndexingFiles = false
    @Published private(set) var recentlyOpenedFileURLs: [URL] = []
    @Published private(set) var pendingEditorNavigation: EditorNavigationTarget?
    @Published var selectedTheme = EditorThemeName.default
    @UnobservedPublished var text = "" {
        didSet {
            guard !isSyncingActiveTabText else { return }
            guard let tab = activeTab else { return }
            if tab.text.utf8.count != text.utf8.count || tab.text != text {
                tab.text = text
            }
        }
    }

    var primaryTab: WorkspaceTab? {
        guard let primaryTabID else { return nil }
        return tabs.first { $0.id == primaryTabID }
    }

    var secondaryTab: WorkspaceTab? {
        guard let secondaryTabID = splitMode.secondaryTabID else { return nil }
        return tabs.first { $0.id == secondaryTabID }
    }

    var activeTabID: UUID? {
        switch focusedPane {
        case .primary:
            return primaryTabID
        case .secondary:
            return splitMode.secondaryTabID ?? primaryTabID
        }
    }

    var activeTab: WorkspaceTab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    var visibleTabIDs: Set<UUID> {
        var ids = Set<UUID>()
        if let primaryTabID {
            ids.insert(primaryTabID)
        }
        if let secondaryTabID = splitMode.secondaryTabID {
            ids.insert(secondaryTabID)
        }
        return ids
    }

    var documentURL: URL? {
        guard case .document(let url) = currentContent else { return nil }
        return url
    }

    var hasUnresolvedDocumentChanges: Bool {
        tabs.contains { $0.hasUnresolvedDocumentChanges }
    }

    var canSave: Bool {
        activeTab?.canSave ?? false
    }

    var previewURL: URL? {
        guard case .readOnlyPreview(let url, _) = currentContent else { return nil }
        return url
    }

    var hasActiveWrite: Bool {
        tabs.contains { $0.hasActiveWrite }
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
    private var isSyncingActiveTabText = false
    private var hasAttemptedLaunchRestoration = false
    private var isRestoringSession = false
    private var pendingSessionSaveTask: Task<Void, Never>?
    private var treeUpdateHistory: [TreeUpdate] = []
    private let maxTreeUpdateHistory = 64
    private struct TabReconciliationState {
        let token: UInt64
        let task: Task<Void, Never>
        var hasPendingPass: Bool
    }

    private var rootGeneration: UInt64 = 0
    private var refreshGeneration: UInt64 = 0
    private var childLoadToken: UInt64 = 0
    private var tabReconciliationGeneration: UInt64 = 0
    private var tabReconciliationStates: [UUID: TabReconciliationState] = [:]
    private var activeTreeRefreshTask: Task<Void, Never>?
    private var activeTreeRefreshIsAllRoots = false
    private var pendingDirectoryChanges: DirectoryChanges?
    private var fileIndexGeneration: UInt64 = 0
    private var activeFileIndexTask: Task<Void, Never>?
    private var activeFileIndexIsAllRoots = false
    private var pendingFileIndexChanges: DirectoryChanges?
    private var loadingNodeTasks: [ObjectIdentifier: (token: UInt64, task: Task<Void, Never>)] = [:]
    private var recentFoldersObserver: AnyCancellable?
    private let recentFoldersStore: RecentFoldersStore
    private let workspaceSessionStore: WorkspaceSessionStore?
    private let sessionSaveDebounce: Duration
    private let documentIO: DocumentIOActor
    private let directoryScanner: DirectoryScannerActor
    private let fileIndex: WorkspaceFileIndexActor
    private let gitRepositoryReader: GitRepositoryReader
    private let trashItemHandler: (URL) throws -> URL?
    private let trashUndoDuration: Duration
    private let errorPresenter: @MainActor (Error, String) -> Void
    private let multiRootOpenConfirmer: @MainActor (URL, Int) -> MultiRootOpenChoice
    private let abandonDocumentPrompt: @MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision
    private let externalConflictPrompt: @MainActor (ExternalDocumentState) -> ExternalConflictDecision
    private let watcher = FSEventsWatcher()

    init(
        windowID: UUID = UUID(),
        restoresPersistedRootsAtLaunch: Bool = true,
        recentFoldersStore: RecentFoldersStore = RecentFoldersStore(),
        workspaceSessionStore: WorkspaceSessionStore? = nil,
        sessionSaveDebounce: Duration = .milliseconds(250),
        documentIODelay: Duration? = nil,
        documentFingerprintObserver: (@Sendable (URL) -> Void)? = nil,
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
        abandonDocumentPrompt: (@MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision)? = nil,
        externalConflictPrompt: (@MainActor (ExternalDocumentState) -> ExternalConflictDecision)? = nil
    ) {
        self.windowID = windowID
        self.restoresPersistedRootsAtLaunch = restoresPersistedRootsAtLaunch
        self.recentFoldersStore = recentFoldersStore
        self.workspaceSessionStore = workspaceSessionStore ?? (
            recentFoldersStore.userDefaults === UserDefaults.standard ? WorkspaceSessionStore.shared : nil
        )
        self.sessionSaveDebounce = sessionSaveDebounce
        self.documentIO = DocumentIOActor(
            testDelay: documentIODelay,
            fingerprintObserver: documentFingerprintObserver
        )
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
        recentFoldersObserver = NotificationCenter.default
            .publisher(for: .recentFoldersDidChange, object: recentFoldersStore.userDefaults)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let latest = self.recentFoldersStore.load()
                    if self.recentFolders != latest {
                        self.recentFolders = latest
                    }
                }
            }
    }

    func cleanupForWindowClose() {
        flushWorkspaceSession()
        cancelPendingLoad()
        cancelTreeTasks()
        cancelAllTabReconciliations()
        clearPendingTrashUndo()
        gitHistoryTask?.cancel()
        gitHistoryTask = nil
        gitHistory?.cancelPendingTasks()
        for tab in tabs {
            tab.cancelAutomaticSave()
        }
        watcher.stop()
    }

    private var shouldPersistWorkspaceSession: Bool {
        restoresPersistedRootsAtLaunch && workspaceSessionStore != nil
    }

    func makeWorkspaceSessionSnapshot() -> WorkspaceSessionSnapshot {
        let sessionSplitMode: WorkspaceSessionSplitMode
        switch splitMode {
        case .single:
            sessionSplitMode = .single
        case .splitTabs(let secondaryTabID, let orientation):
            if let secondaryURL = tab(id: secondaryTabID)?.url.standardizedFileURL {
                sessionSplitMode = .splitTabs(secondaryTabPath: secondaryURL.path, orientation: orientation)
            } else {
                sessionSplitMode = .single
            }
        case .markdownPreview(let orientation):
            sessionSplitMode = .markdownPreview(orientation: orientation)
        }

        return WorkspaceSessionSnapshot(
            rootFolderPaths: roots.map { $0.url.standardizedFileURL.path },
            openTabPaths: tabs.map { $0.url.standardizedFileURL.path },
            primaryTabPath: primaryTab?.url.standardizedFileURL.path,
            focusedPane: focusedPane,
            splitMode: sessionSplitMode,
            splitOrientation: splitOrientation
        )
    }

    func flushWorkspaceSession() {
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil
        guard shouldPersistWorkspaceSession, !isRestoringSession, let store = workspaceSessionStore else {
            return
        }
        _ = store.saveSync(makeWorkspaceSessionSnapshot())
    }

    private func scheduleWorkspaceSessionSave() {
        guard shouldPersistWorkspaceSession, !isRestoringSession, let store = workspaceSessionStore else {
            return
        }
        pendingSessionSaveTask?.cancel()
        let delay = sessionSaveDebounce
        pendingSessionSaveTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.shouldPersistWorkspaceSession, !self.isRestoringSession else {
                return
            }
            self.pendingSessionSaveTask = nil
            store.saveAsync(self.makeWorkspaceSessionSnapshot())
        }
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
        guard await confirmCanAbandonAllDocuments() else { return false }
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
        closeAllTabsWithoutConfirmation()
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
        let affectedTabs = tabs.filter { $0.url.pathComponents.starts(with: rootComponents) }
        if !affectedTabs.isEmpty {
            guard await confirmCanAbandon(tabs: affectedTabs) else { return false }
            removeTabsWithoutConfirmation(ids: Set(affectedTabs.map(\.id)))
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
        cancelAllTabReconciliations()
        roots = newRoots
        let rootURLs = newRoots.map(\.url)
        recentFoldersStore.saveRootFolderPaths(rootURLs.map(\.path))
        scheduleWorkspaceSessionSave()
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
        guard restoresPersistedRootsAtLaunch, roots.isEmpty else { return }

        if let snapshot = workspaceSessionStore?.load() {
            isRestoringSession = true
            var seenRoots = Set<String>()
            let restoredRoots = snapshot.rootFolderPaths.compactMap { path -> FileNode? in
                guard (path as NSString).isAbsolutePath else { return nil }
                let url = URL(fileURLWithPath: path, isDirectory: true)
                guard Self.isExistingDirectory(url) else { return nil }
                let resolvedKey = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenRoots.insert(resolvedKey).inserted else { return nil }
                return FileNode(url: url, isDirectory: true)
            }
            replaceRoots(with: restoredRoots)
            treeSelectionURL = restoredRoots.first?.url
            for root in restoredRoots {
                await preloadChildren(for: root)
            }

            if WorkspaceSessionPreferences.isSessionRestorationEnabled(in: recentFoldersStore.userDefaults),
               !restoredRoots.isEmpty {
                await restoreTabsAndSplitLayout(from: snapshot)
            }
            isRestoringSession = false
            scheduleWorkspaceSessionSave()
            return
        }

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

    private func restoreTabsAndSplitLayout(from snapshot: WorkspaceSessionSnapshot) async {
        var seenPaths = Set<String>()
        var candidateURLs: [URL] = []
        for rawPath in snapshot.openTabPaths {
            guard (rawPath as NSString).isAbsolutePath else { continue }
            let standardizedURL = URL(fileURLWithPath: rawPath).standardizedFileURL
            let resolvedKey = standardizedURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard seenPaths.insert(resolvedKey).inserted else { continue }
            guard isURLWithinCurrentRoots(standardizedURL) else { continue }
            candidateURLs.append(standardizedURL)
        }

        for url in candidateURLs {
            _ = await openFile(at: url, presentsError: false)
        }

        splitOrientation = snapshot.splitOrientation

        guard !tabs.isEmpty else {
            primaryTabID = nil
            splitMode = .single
            focusedPane = .primary
            syncActiveTabProjection()
            treeSelectionURL = roots.first?.url
            return
        }

        if let primaryPath = snapshot.primaryTabPath,
           let matchedPrimary = tab(matchingPersistedPath: primaryPath) {
            primaryTabID = matchedPrimary.id
        } else {
            primaryTabID = tabs.first?.id
        }

        switch snapshot.splitMode {
        case .single:
            splitMode = .single
            focusedPane = .primary
        case .splitTabs(let secondaryTabPath, let orientation):
            if let secondaryTab = tab(matchingPersistedPath: secondaryTabPath),
               secondaryTab.id != primaryTabID {
                splitOrientation = orientation
                splitMode = .splitTabs(secondaryTabID: secondaryTab.id, orientation: orientation)
                focusedPane = snapshot.focusedPane
            } else {
                splitMode = .single
                focusedPane = .primary
            }
        case .markdownPreview(let orientation):
            if primaryTab?.isMarkdownPreviewable == true {
                splitOrientation = orientation
                splitMode = .markdownPreview(orientation: orientation)
                focusedPane = .primary
            } else {
                splitMode = .single
                focusedPane = .primary
            }
        }

        normalizePaneState()
        syncActiveTabProjection()
        treeSelectionURL = activeTab?.url ?? roots.first?.url
    }

    private func isURLWithinCurrentRoots(_ url: URL) -> Bool {
        guard !roots.isEmpty else { return false }
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        return roots.contains { root in
            let resolvedRoot = root.url.resolvingSymlinksInPath().standardizedFileURL
            return resolvedURL.pathComponents.starts(with: resolvedRoot.pathComponents)
        }
    }

    private func tab(matchingPersistedPath path: String) -> WorkspaceTab? {
        guard (path as NSString).isAbsolutePath else { return nil }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        if let exact = tabs.first(where: { $0.url == standardized }) {
            return exact
        }
        let resolved = standardized.resolvingSymlinksInPath().standardizedFileURL
        return tabs.first { $0.url.resolvingSymlinksInPath().standardizedFileURL == resolved }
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
            cancelPendingLoad()
            if let existing = tab(for: standardizedURL) {
                if existing.content != content {
                    resetTab(existing, to: content)
                }
                activateTab(existing.id, in: focusedPane)
                treeSelectionURL = content.url
                recordRecentlyOpenedFile(content.url)
                return true
            }
            let newTab = makeTab(content: content)
            appendAndActivateTab(newTab)
            treeSelectionURL = content.url
            recordRecentlyOpenedFile(content.url)
            return true
        case .readOnlyPreview(let previewURL, _):
            cancelPendingLoad()
            if let existing = tab(for: standardizedURL) {
                if existing.content != content {
                    resetTab(existing, to: content)
                }
                activateTab(existing.id, in: focusedPane)
                reloadPreview(for: existing)
                treeSelectionURL = content.url
                recordRecentlyOpenedFile(content.url)
                return true
            }
            let newTab = makeTab(content: content)
            newTab.previewFingerprint = try? FileFingerprint(url: previewURL)
            newTab.previewRevision += 1
            appendAndActivateTab(newTab)
            treeSelectionURL = content.url
            recordRecentlyOpenedFile(content.url)
            return true
        }
    }

    func reloadPreview(for tab: WorkspaceTab) {
        guard case .readOnlyPreview(let url, _) = tab.content else { return }
        tab.previewFingerprint = try? FileFingerprint(url: url)
        tab.previewRevision += 1
        if tab.id == activeTab?.id {
            syncActiveTabProjection()
        }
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
        if let existing = tab(for: standardizedURL), case .document = existing.content {
            cancelPendingLoad()
            activateTab(existing.id, in: focusedPane)
            treeSelectionURL = standardizedURL
            return true
        }

        do {
            guard let loaded = try await performLatestDocumentLoad(at: standardizedURL) else {
                return false
            }
            if let existing = tab(for: standardizedURL) {
                cancelTabReconciliation(for: existing.id)
                existing.applyLoadedDocument(
                    url: standardizedURL,
                    text: loaded.text,
                    fingerprint: loaded.fingerprint,
                    editorKind: loaded.editorKind
                )
                activateTab(existing.id, in: focusedPane)
            } else {
                let newTab = makeTab(content: .document(standardizedURL))
                newTab.applyLoadedDocument(
                    url: standardizedURL,
                    text: loaded.text,
                    fingerprint: loaded.fingerprint,
                    editorKind: loaded.editorKind
                )
                appendAndActivateTab(newTab)
            }
            treeSelectionURL = standardizedURL
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard presentsError else { return false }
            let unsupported = WorkspaceContent.unsupportedFile(
                standardizedURL,
                reason: error.localizedDescription
            )
            if let existing = tab(for: standardizedURL) {
                resetTab(existing, to: unsupported)
                activateTab(existing.id, in: focusedPane)
            } else {
                let newTab = makeTab(content: unsupported)
                appendAndActivateTab(newTab)
            }
            treeSelectionURL = standardizedURL
            return true
        }
    }

    private func showUnsupportedFile(_ url: URL, error: any Error, presentsError: Bool) async -> Bool {
        guard presentsError else { return false }
        cancelPendingLoad()
        let unsupported = WorkspaceContent.unsupportedFile(url, reason: error.localizedDescription)
        if let existing = tab(for: url) {
            resetTab(existing, to: unsupported)
            activateTab(existing.id, in: focusedPane)
        } else {
            let newTab = makeTab(content: unsupported)
            appendAndActivateTab(newTab)
        }
        treeSelectionURL = url
        return true
    }

    func tab(for url: URL) -> WorkspaceTab? {
        let standardized = url.standardizedFileURL
        return tabs.first { $0.url == standardized }
    }

    func tab(id: UUID) -> WorkspaceTab? {
        tabs.first { $0.id == id }
    }

    func selectTab(id: UUID, in pane: WorkspacePane? = nil) {
        guard let target = tab(id: id) else { return }
        let targetPane = pane ?? focusedPane
        activateTab(target.id, in: targetPane)
        treeSelectionURL = target.url
    }

    func focusPane(_ pane: WorkspacePane) {
        let resolvedPane: WorkspacePane
        switch splitMode {
        case .splitTabs:
            resolvedPane = pane
        case .single, .markdownPreview:
            resolvedPane = .primary
        }
        guard focusedPane != resolvedPane else { return }
        focusedPane = resolvedPane
        syncActiveTabProjection()
        if let activeURL = activeTab?.url {
            treeSelectionURL = activeURL
        }
        scheduleWorkspaceSessionSave()
    }

    @discardableResult
    func closeTab(id: UUID) async -> Bool {
        guard let target = tab(id: id) else { return false }
        guard await confirmCanAbandon(tab: target) else { return false }
        removeTabsWithoutConfirmation(ids: [id])
        return true
    }

    @discardableResult
    func closeActiveTab() async -> Bool {
        guard let activeTabID else { return false }
        return await closeTab(id: activeTabID)
    }

    @discardableResult
    func closeOtherTabs(keeping id: UUID) async -> Bool {
        guard tab(id: id) != nil else { return false }
        let others = tabs.filter { $0.id != id }
        guard !others.isEmpty else { return true }
        guard await confirmCanAbandon(tabs: others) else { return false }
        removeTabsWithoutConfirmation(ids: Set(others.map(\.id)))
        return true
    }

    func selectNextTab() {
        guard tabs.count > 1, let activeTabID,
              let index = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let nextIndex = (index + 1) % tabs.count
        selectTab(id: tabs[nextIndex].id)
    }

    func selectPreviousTab() {
        guard tabs.count > 1, let activeTabID,
              let index = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let previousIndex = (index - 1 + tabs.count) % tabs.count
        selectTab(id: tabs[previousIndex].id)
    }

    var canSplitPane: Bool {
        if splitMode.isSplit {
            return true
        }
        guard let primary = primaryTab else { return false }
        return tabs.count > 1 || primary.isMarkdownPreviewable
    }

    func toggleSplitPane() {
        switch splitMode {
        case .single:
            guard let primary = primaryTab else { return }
            if let other = tabs.first(where: { $0.id != primary.id }) {
                splitMode = .splitTabs(secondaryTabID: other.id, orientation: splitOrientation)
            } else if primary.isMarkdownPreviewable {
                splitMode = .markdownPreview(orientation: splitOrientation)
            } else {
                return
            }
            normalizePaneState()
            syncActiveTabProjection()
            scheduleWorkspaceSessionSave()
        case .splitTabs, .markdownPreview:
            closeSplitPane()
        }
    }

    func openTabInSecondaryPane(id: UUID) {
        guard let target = tab(id: id) else { return }
        if primaryTabID == nil {
            primaryTabID = target.id
            splitMode = .single
            focusedPane = .primary
        } else if primaryTabID == target.id {
            if target.isMarkdownPreviewable {
                splitMode = .markdownPreview(orientation: splitOrientation)
                focusedPane = .primary
            } else {
                focusedPane = .primary
            }
        } else {
            splitMode = .splitTabs(secondaryTabID: target.id, orientation: splitOrientation)
            focusedPane = .secondary
        }
        normalizePaneState()
        syncActiveTabProjection()
        treeSelectionURL = activeTab?.url
        scheduleWorkspaceSessionSave()
    }

    func closeSplitPane() {
        splitMode = .single
        focusedPane = .primary
        normalizePaneState()
        syncActiveTabProjection()
        scheduleWorkspaceSessionSave()
    }

    func toggleSplitOrientation() {
        splitOrientation = splitOrientation.toggled
        switch splitMode {
        case .single:
            break
        case .splitTabs(let secondaryTabID, _):
            splitMode = .splitTabs(secondaryTabID: secondaryTabID, orientation: splitOrientation)
        case .markdownPreview:
            splitMode = .markdownPreview(orientation: splitOrientation)
        }
        scheduleWorkspaceSessionSave()
    }

    private func makeTab(content: WorkspaceContent) -> WorkspaceTab {
        let tab = WorkspaceTab(content: content)
        tab.onTextEdited = { [weak self] editedTab in
            self?.handleTabTextEdited(editedTab)
        }
        return tab
    }

    private func appendAndActivateTab(_ tab: WorkspaceTab) {
        if let activeID = activeTabID,
           let activeIndex = tabs.firstIndex(where: { $0.id == activeID }) {
            tabs.insert(tab, at: activeIndex + 1)
        } else {
            tabs.append(tab)
        }
        activateTab(tab.id, in: focusedPane)
    }

    private func activateTab(_ id: UUID, in pane: WorkspacePane) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        switch (pane, splitMode) {
        case (.secondary, .splitTabs(_, let orientation)):
            if primaryTabID == id {
                if tab(id: id)?.isMarkdownPreviewable == true {
                    splitMode = .markdownPreview(orientation: orientation)
                }
                focusedPane = .primary
            } else {
                splitMode = .splitTabs(secondaryTabID: id, orientation: orientation)
                focusedPane = .secondary
            }
        case (.primary, .splitTabs(let secondaryID, let orientation)):
            if secondaryID == id {
                if tab(id: id)?.isMarkdownPreviewable == true {
                    primaryTabID = id
                    splitMode = .markdownPreview(orientation: orientation)
                    focusedPane = .primary
                } else {
                    focusedPane = .secondary
                }
            } else {
                primaryTabID = id
                focusedPane = .primary
            }
        default:
            primaryTabID = id
            focusedPane = .primary
            if case .markdownPreview = splitMode, tab(id: id)?.isMarkdownPreviewable != true {
                splitMode = .single
            }
        }
        normalizePaneState()
        syncActiveTabProjection()
        scheduleWorkspaceSessionSave()
    }

    private func closeAllTabsWithoutConfirmation() {
        cancelPendingLoad()
        cancelAllTabReconciliations()
        for tab in tabs {
            tab.cancelAutomaticSave()
        }
        tabs.removeAll()
        primaryTabID = nil
        splitMode = .single
        focusedPane = .primary
        syncActiveTabProjection()
        scheduleWorkspaceSessionSave()
    }

    private func removeTabsWithoutConfirmation(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let previousTabs = tabs
        let removedPrimaryIndex = primaryTabID.flatMap { id in
            previousTabs.firstIndex(where: { $0.id == id })
        }
        for tab in tabs where ids.contains(tab.id) {
            cancelTabReconciliation(for: tab.id)
            tab.cancelAutomaticSave()
        }
        tabs.removeAll { ids.contains($0.id) }

        if let currentPrimary = primaryTabID, ids.contains(currentPrimary) {
            if tabs.isEmpty {
                primaryTabID = nil
            } else if let idx = removedPrimaryIndex {
                let candidateIndex = min(idx, tabs.count - 1)
                primaryTabID = tabs[candidateIndex].id
            } else {
                primaryTabID = tabs.first?.id
            }
        }

        if case .splitTabs(let secondaryID, _) = splitMode, ids.contains(secondaryID) {
            splitMode = .single
            focusedPane = .primary
        }

        normalizePaneState()
        syncActiveTabProjection()
        scheduleWorkspaceSessionSave()
    }

    private func normalizePaneState() {
        guard !tabs.isEmpty else {
            primaryTabID = nil
            splitMode = .single
            focusedPane = .primary
            return
        }
        if let primaryTabID, !tabs.contains(where: { $0.id == primaryTabID }) {
            self.primaryTabID = tabs.first?.id
        } else if primaryTabID == nil {
            primaryTabID = tabs.first?.id
        }

        switch splitMode {
        case .single:
            focusedPane = .primary
        case .splitTabs(let secondaryTabID, let orientation):
            if !tabs.contains(where: { $0.id == secondaryTabID }) {
                splitMode = .single
                focusedPane = .primary
            } else if secondaryTabID == primaryTabID {
                if primaryTab?.isMarkdownPreviewable == true {
                    splitMode = .markdownPreview(orientation: orientation)
                } else {
                    splitMode = .single
                }
                focusedPane = .primary
            }
        case .markdownPreview:
            focusedPane = .primary
            if primaryTab?.isMarkdownPreviewable != true {
                splitMode = .single
            }
        }
    }

    private func handleTabTextEdited(_ tab: WorkspaceTab) {
        if tab.id == activeTab?.id {
            if isDirty != tab.isDirty {
                isDirty = tab.isDirty
            }
            if automaticSaveError != tab.automaticSaveError {
                automaticSaveError = tab.automaticSaveError
            }
            if text.utf8.count != tab.text.utf8.count || text != tab.text {
                isSyncingActiveTabText = true
                text = tab.text
                isSyncingActiveTabText = false
            }
        }
        scheduleAutomaticSave(for: tab)
    }

    private func syncActiveTabProjection() {
        guard let tab = activeTab else {
            if currentContent != nil { currentContent = nil }
            documentEditorKind = .source
            if isDirty { isDirty = false }
            if externalDocumentState != .synced { externalDocumentState = .synced }
            if automaticSaveError != nil { automaticSaveError = nil }
            if !text.isEmpty {
                isSyncingActiveTabText = true
                text = ""
                isSyncingActiveTabText = false
            }
            return
        }
        if currentContent != tab.content {
            currentContent = tab.content
        }
        if documentRevision != tab.documentRevision {
            documentRevision = tab.documentRevision
        }
        documentEditorKind = tab.documentEditorKind
        if previewRevision != tab.previewRevision {
            previewRevision = tab.previewRevision
        }
        if isDirty != tab.isDirty {
            isDirty = tab.isDirty
        }
        if externalDocumentState != tab.externalDocumentState {
            externalDocumentState = tab.externalDocumentState
        }
        if automaticSaveError != tab.automaticSaveError {
            automaticSaveError = tab.automaticSaveError
        }
        if text.utf8.count != tab.text.utf8.count || text != tab.text {
            isSyncingActiveTabText = true
            text = tab.text
            isSyncingActiveTabText = false
        }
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
        guard let tab = activeTab else { return true }
        return await save(tab: tab)
    }

    @discardableResult
    func save(tab: WorkspaceTab) async -> Bool {
        tab.cancelAutomaticSave()
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        guard let documentURL = tab.documentURL, tab.isDirty || tab.externalDocumentState.hasIssue else { return true }
        let state = await detectExternalState(for: tab, at: documentURL)
        if state.hasIssue {
            switch externalConflictPrompt(state) {
            case .overwrite:
                break
            case .reload:
                return await reloadDocument(for: tab, at: documentURL, presentsError: true)
            case .cancel:
                return false
            }
        }

        return await writeCurrentDocument(for: tab, at: documentURL, presentsError: true)
    }

    @discardableResult
    func overwriteDiskFromBuffer(presentsError: Bool = true) async -> Bool {
        guard let tab = activeTab else { return false }
        return await overwriteDiskFromBuffer(tab: tab, presentsError: presentsError)
    }

    @discardableResult
    func overwriteDiskFromBuffer(tab: WorkspaceTab, presentsError: Bool = true) async -> Bool {
        tab.cancelAutomaticSave()
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        guard let documentURL = tab.documentURL else { return false }
        return await writeCurrentDocument(for: tab, at: documentURL, presentsError: presentsError)
    }

    @discardableResult
    func reloadFromDisk(presentsError: Bool = true) async -> Bool {
        guard let tab = activeTab else { return false }
        return await reloadFromDisk(tab: tab, presentsError: presentsError)
    }

    @discardableResult
    func reloadFromDisk(tab: WorkspaceTab, presentsError: Bool = true) async -> Bool {
        tab.cancelAutomaticSave()
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        guard let documentURL = tab.documentURL else { return false }
        return await reloadDocument(for: tab, at: documentURL, presentsError: presentsError)
    }

    func closeCurrentDocument() {
        guard let tab = activeTab, tab.documentURL != nil else { return }
        closeDocument(tab: tab)
    }

    func closeDocument(tab: WorkspaceTab) {
        guard tab.documentURL != nil else { return }
        removeTabsWithoutConfirmation(ids: [tab.id])
    }

    func confirmCanAbandonCurrentDocument() async -> Bool {
        guard let tab = activeTab else { return true }
        return await confirmCanAbandon(tab: tab)
    }

    func confirmCanAbandonAllDocuments() async -> Bool {
        await confirmCanAbandon(tabs: tabs)
    }

    func confirmCanAbandon(tabs targetTabs: [WorkspaceTab]) async -> Bool {
        for tab in targetTabs {
            guard await confirmCanAbandon(tab: tab) else {
                return false
            }
        }
        return true
    }

    func confirmCanAbandon(tab: WorkspaceTab) async -> Bool {
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        while tab.isDirty, tab.pendingAutomaticSave != nil {
            let saved = await saveAutomatically(tab: tab)
            if !saved { break }
        }
        guard tab.hasUnresolvedDocumentChanges else { return true }
        guard let documentURL = tab.documentURL else { return true }

        let state = await detectExternalState(for: tab, at: documentURL)
        switch abandonDocumentPrompt(tab.displayName, state) {
        case .save:
            return state.hasIssue
                ? await writeCurrentDocument(for: tab, at: documentURL, presentsError: true)
                : await save(tab: tab)
        case .reload:
            _ = await reloadDocument(for: tab, at: documentURL, presentsError: true)
            return false
        case .discard:
            return true
        case .cancel:
            return false
        }
    }

    private func writeCurrentDocument(for tab: WorkspaceTab, at url: URL, presentsError: Bool) async -> Bool {
        do {
            try await writeDocument(for: tab, at: url)
            return true
        } catch {
            if presentsError {
                presentError(error, title: "保存失败")
            }
            return false
        }
    }

    private func reloadDocument(for tab: WorkspaceTab, at url: URL, presentsError: Bool) async -> Bool {
        do {
            return try await loadDocumentIntoTab(tab, at: url)
        } catch is CancellationError {
            return false
        } catch {
            if presentsError {
                presentError(error, title: "重新载入失败")
            }
            return false
        }
    }

    private static func presentExternalConflictAlert(for externalState: ExternalDocumentState) -> ExternalConflictDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch externalState {
        case .modifiedOnDisk:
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
        case .deletedOrMoved:
            alert.messageText = "文件已被外部删除或移动"
            alert.informativeText = "选择重新创建文件以保存当前内容，或取消。"
            alert.addButton(withTitle: "重新创建文件")
            alert.addButton(withTitle: "取消")
            return alert.runModal() == .alertFirstButtonReturn ? .overwrite : .cancel
        case .unreadableOnDisk(let reason):
            alert.messageText = "磁盘文件无法读取"
            alert.informativeText = "\(reason)\n选择覆盖磁盘版本，或取消。"
            alert.addButton(withTitle: "覆盖磁盘")
            alert.addButton(withTitle: "取消")
            return alert.runModal() == .alertFirstButtonReturn ? .overwrite : .cancel
        case .synced:
            return .overwrite
        }
    }

    private static func presentAbandonDocumentAlert(
        documentDisplayName: String,
        externalState: ExternalDocumentState
    ) -> AbandonDocumentDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch externalState {
        case .synced:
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
        case .modifiedOnDisk:
            alert.messageText = "“\(documentDisplayName)”在磁盘上已被修改"
            alert.informativeText = "当前有未保存修改。选择覆盖磁盘、重新载入磁盘内容、放弃修改，或取消。"
            alert.addButton(withTitle: "覆盖磁盘")
            alert.addButton(withTitle: "重新载入")
            alert.addButton(withTitle: "放弃修改")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                return .save
            case .alertSecondButtonReturn:
                return .reload
            case .alertThirdButtonReturn:
                return .discard
            default:
                return .cancel
            }
        case .deletedOrMoved:
            alert.messageText = "“\(documentDisplayName)”已被外部删除或移动"
            alert.informativeText = "当前有未保存修改。选择重新创建并继续、放弃修改，或取消。"
            alert.addButton(withTitle: "重新创建并继续")
            alert.addButton(withTitle: "放弃修改")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                return .save
            case .alertSecondButtonReturn:
                return .discard
            default:
                return .cancel
            }
        case .unreadableOnDisk(let reason):
            alert.messageText = "“\(documentDisplayName)”的磁盘文件无法读取"
            alert.informativeText = "\(reason)\n当前有未保存修改。选择覆盖磁盘、放弃修改，或取消。"
            alert.addButton(withTitle: "覆盖磁盘")
            alert.addButton(withTitle: "放弃修改")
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
    func renameItem(
        at url: URL,
        to newName: String,
        presentsError: Bool = true,
        registerUndo: Bool = true
    ) async -> Bool {
        let oldURL = url.standardizedFileURL
        let affectedTabs = tabs.filter { Self.url($0.url, isSameOrDescendantOf: oldURL) }
        for tab in affectedTabs {
            tab.cancelAutomaticSave()
            if let activeWrite = tab.inFlightWriteTask {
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
        for target in outcome.documentsToLoad {
            await loadRenamedDocument(into: target.tabID, at: target.url, presentsError: presentsError)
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
    func trashItem(
        at url: URL,
        presentsError: Bool = true,
        registerUndo: Bool = true
    ) async -> Bool {
        let targetURL = url.standardizedFileURL
        guard isModifiableItem(at: targetURL), root(containing: targetURL) != nil else { return false }

        let affectedTabs = tabs.filter { Self.url($0.url, isSameOrDescendantOf: targetURL) }
        if !affectedTabs.isEmpty {
            for tab in affectedTabs {
                tab.cancelAutomaticSave()
            }
            guard await confirmCanAbandon(tabs: affectedTabs) else { return false }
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

        let affectedTabs = tabs.filter { Self.url($0.url, isSameOrDescendantOf: targetURL) }
        for tab in affectedTabs {
            tab.cancelAutomaticSave()
        }

        let activeAffectedTab = activeTab.flatMap { active in
            affectedTabs.contains(where: { $0.id == active.id }) ? active : nil
        } ?? affectedTabs.first
        let capturedDocumentURL = activeAffectedTab?.documentURL
        let restoredTabs = affectedTabs.map { tab in
            RestoredTabSnapshot(
                url: tab.url,
                hadDirtyDocument: tab.isDirty,
                text: tab.isDirty ? tab.text : nil
            )
        }

        do {
            let resultingURL = try trashItemHandler(targetURL)
            if !affectedTabs.isEmpty {
                removeTabsWithoutConfirmation(ids: Set(affectedTabs.map(\.id)))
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
                    restoredDocumentURL: capturedDocumentURL,
                    restoredTabs: restoredTabs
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
        let documentsToLoad: [(tabID: UUID, url: URL)]
    }

    private func performRenameNow(
        from oldURL: URL,
        to newName: String,
        presentsError: Bool,
        registerUndo: Bool
    ) -> RenameOutcome? {
        guard isModifiableItem(at: oldURL), let root = root(containing: oldURL) else { return nil }

        if oldURL.lastPathComponent == newName {
            return RenameOutcome(documentsToLoad: [])
        }

        let parentURL = oldURL.deletingLastPathComponent().standardizedFileURL
        let newURL: URL
        let affectedTabs = tabs.filter { Self.url($0.url, isSameOrDescendantOf: oldURL) }
        do {
            try DocumentIO.validateNewItemName(newName)
            let values = try? oldURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true
            newURL = parentURL.appendingPathComponent(newName, isDirectory: isDirectory).standardizedFileURL

            for tab in affectedTabs {
                tab.cancelAutomaticSave()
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

        var documentsToLoad: [(tabID: UUID, url: URL)] = []
        for tab in affectedTabs {
            guard let remappedContentURL = Self.remappedURL(tab.url, from: oldURL, to: newURL) else {
                continue
            }
            cancelTabReconciliation(for: tab.id)
            let existingContent = tab.content
            let updatedContent = WorkspaceContent(fileURL: remappedContentURL)
            switch (existingContent, updatedContent) {
            case (.document, .document(let newDocumentURL)):
                tab.content = .document(newDocumentURL)
                tab.fingerprint = try? FileFingerprint(url: newDocumentURL)
                tab.externalDocumentState = .synced
                tab.automaticSaveError = nil
                if tab.isDirty {
                    scheduleAutomaticSave(for: tab)
                }
            case (.document, .image), (.document, .readOnlyPreview), (.document, .unsupportedFile):
                if tab.isDirty {
                    tab.content = .document(remappedContentURL)
                    tab.fingerprint = try? FileFingerprint(url: remappedContentURL)
                    tab.externalDocumentState = .synced
                    tab.automaticSaveError = nil
                    scheduleAutomaticSave(for: tab)
                } else {
                    resetTab(tab, to: updatedContent)
                }
            case (.image, .image), (.image, .readOnlyPreview), (.image, .unsupportedFile),
                 (.readOnlyPreview, .image), (.readOnlyPreview, .readOnlyPreview), (.readOnlyPreview, .unsupportedFile),
                 (.unsupportedFile, .image), (.unsupportedFile, .readOnlyPreview), (.unsupportedFile, .unsupportedFile):
                tab.content = updatedContent
                if case .readOnlyPreview(let url, _) = updatedContent {
                    tab.previewFingerprint = try? FileFingerprint(url: url)
                } else {
                    tab.previewFingerprint = nil
                }
            case (.image, .document(let newDocumentURL)),
                 (.readOnlyPreview, .document(let newDocumentURL)),
                 (.unsupportedFile, .document(let newDocumentURL)):
                documentsToLoad.append((tabID: tab.id, url: newDocumentURL))
            }
        }

        normalizePaneState()
        syncActiveTabProjection()
        if !affectedTabs.isEmpty {
            scheduleWorkspaceSessionSave()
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
                    ) {
                        for item in outcome.documentsToLoad {
                            Task { @MainActor in
                                await target.loadRenamedDocument(into: item.tabID, at: item.url, presentsError: presentsError)
                            }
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

        return RenameOutcome(documentsToLoad: documentsToLoad)
    }

    private func loadRenamedDocument(into tabID: UUID, at url: URL, presentsError: Bool) async {
        guard let targetTab = tab(id: tabID) else { return }
        do {
            _ = try await loadDocumentIntoTab(targetTab, at: url)
        } catch {
            if presentsError {
                resetTab(targetTab, to: .unsupportedFile(url, reason: error.localizedDescription))
                syncActiveTabProjection()
            } else {
                removeTabsWithoutConfirmation(ids: [tabID])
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
                    let affectedTabs = target.tabs.filter {
                        Self.url($0.url, isSameOrDescendantOf: record.originalURL)
                    }
                    let hasDirtyOrActive = affectedTabs.contains {
                        $0.hasUnresolvedDocumentChanges || $0.hasActiveWrite
                    }
                    if hasDirtyOrActive {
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
        guard !record.restoredTabs.isEmpty else { return }
        for snapshot in record.restoredTabs where Self.url(snapshot.url, isSameOrDescendantOf: record.originalURL) {
            let opened = await openFile(at: snapshot.url)
            if opened, snapshot.hadDirtyDocument, let restoredText = snapshot.text,
               let tab = tab(for: snapshot.url) {
                tab.text = restoredText
            }
        }
        if let preferredURL = record.restoredDocumentURL, let preferredTab = tab(for: preferredURL) {
            selectTab(id: preferredTab.id)
        }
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

    private func scheduleAutomaticSave(for tab: WorkspaceTab) {
        tab.cancelAutomaticSave()
        guard tab.isDirty, tab.externalDocumentState == .synced else { return }

        tab.pendingAutomaticSave = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, let tab else { return }
            tab.pendingAutomaticSave = nil
            _ = await self.saveAutomatically(tab: tab)
        }
    }

    private func cancelPendingLoad() {
        loadGeneration &+= 1
        pendingLoadTask?.cancel()
        pendingLoadTask = nil
    }

    private func saveAutomatically(tab: WorkspaceTab) async -> Bool {
        tab.cancelAutomaticSave()
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        guard tab.isDirty, let url = tab.documentURL, tab.externalDocumentState == .synced else { return false }
        let textSnapshot = tab.text
        let expectedFingerprint = tab.fingerprint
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
                        tab: tab,
                        url: url,
                        textSnapshot: textSnapshot,
                        updatedFingerprint: updatedFingerprint
                    )
                    return true
                case .conflict(let externalState):
                    if tab.documentURL == url {
                        tab.externalDocumentState = externalState
                        if tab.id == activeTab?.id {
                            syncActiveTabProjection()
                        }
                    }
                    return false
                }
            } catch {
                if tab.documentURL == url {
                    tab.automaticSaveError = error.localizedDescription
                    if tab.id == activeTab?.id {
                        syncActiveTabProjection()
                    }
                }
                return false
            }
        }
        let trackedTask = Task<Void, Never> {
            _ = await writeTask.value
        }
        tab.inFlightWriteTask = trackedTask
        let succeeded = await writeTask.value
        if tab.inFlightWriteTask == trackedTask {
            tab.inFlightWriteTask = nil
        }
        return succeeded
    }

    private func detectExternalState(for tab: WorkspaceTab, at url: URL) async -> ExternalDocumentState {
        let detectedState = await documentIO.inspectExternalState(at: url, expectedFingerprint: tab.fingerprint)
        guard tab.documentURL == url else { return .synced }
        if tab.externalDocumentState != detectedState {
            tab.externalDocumentState = detectedState
            if tab.id == activeTab?.id {
                syncActiveTabProjection()
            }
        }
        return detectedState
    }

    private func writeDocument(for tab: WorkspaceTab, at url: URL) async throws {
        let textSnapshot = tab.text
        let writeTask = Task<Void, Error> {
            let updatedFingerprint = try await documentIO.write(text: textSnapshot, to: url)
            finishSuccessfulWrite(
                tab: tab,
                url: url,
                textSnapshot: textSnapshot,
                updatedFingerprint: updatedFingerprint
            )
        }
        let trackedTask = Task<Void, Never> {
            _ = try? await writeTask.value
        }
        tab.inFlightWriteTask = trackedTask
        do {
            try await writeTask.value
            if tab.inFlightWriteTask == trackedTask {
                tab.inFlightWriteTask = nil
            }
        } catch {
            if tab.inFlightWriteTask == trackedTask {
                tab.inFlightWriteTask = nil
            }
            throw error
        }
    }

    private func finishSuccessfulWrite(
        tab: WorkspaceTab,
        url: URL,
        textSnapshot: String,
        updatedFingerprint: FileFingerprint
    ) {
        guard tab.documentURL == url else { return }
        tab.fingerprint = updatedFingerprint
        tab.savedText = textSnapshot
        let nextDirty = tab.text.utf8.count != tab.savedText.utf8.count || tab.text != tab.savedText
        if tab.isDirty != nextDirty {
            tab.isDirty = nextDirty
        }
        tab.externalDocumentState = .synced
        tab.automaticSaveError = nil
        if tab.id == activeTab?.id {
            syncActiveTabProjection()
        }
        if tab.isDirty {
            scheduleAutomaticSave(for: tab)
        }
    }

    private func performLatestDocumentLoad(at url: URL) async throws -> DocumentLoadResult? {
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
            return nil
        } catch {
            if loadGeneration == generation {
                pendingLoadTask = nil
            }
            guard !Task.isCancelled, loadGeneration == generation else { return nil }
            throw error
        }
        if loadGeneration == generation {
            pendingLoadTask = nil
        }
        guard !Task.isCancelled, loadGeneration == generation else { return nil }
        return loaded
    }

    private func loadDocumentIntoTab(
        _ tab: WorkspaceTab,
        at url: URL,
        requiresCleanMatchingDocument: Bool = false
    ) async throws -> Bool {
        let loaded = try await documentIO.load(at: url)
        guard !Task.isCancelled, tabs.contains(where: { $0.id == tab.id }) else { return false }
        if requiresCleanMatchingDocument {
            guard tab.documentURL == url else { return false }
            if tab.isDirty {
                tab.externalDocumentState = .modifiedOnDisk
                if tab.id == activeTab?.id {
                    syncActiveTabProjection()
                }
                return false
            }
        }
        tab.applyLoadedDocument(
            url: url,
            text: loaded.text,
            fingerprint: loaded.fingerprint,
            editorKind: loaded.editorKind
        )
        if tab.id == activeTab?.id {
            syncActiveTabProjection()
        }
        return true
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
        let openTabsSnapshot = tabs
        if !openTabsSnapshot.isEmpty {
            let matcher = changes.makeFileMatcher()
            for tab in openTabsSnapshot {
                if let documentURL = tab.documentURL, matcher.matches(fileURL: documentURL) {
                    scheduleExternalReconciliation(for: tab)
                } else if let previewURL = tab.previewURL, matcher.matches(fileURL: previewURL) {
                    scheduleExternalReconciliation(for: tab)
                }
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
        indexedFiles = []
        guard !rootURLs.isEmpty else {
            recentlyOpenedFileURLs = []
            return
        }
        let activeRootComponents = rootURLs.map { $0.resolvingSymlinksInPath().pathComponents }
        recentlyOpenedFileURLs.removeAll { url in
            let components = url.resolvingSymlinksInPath().pathComponents
            return !activeRootComponents.contains { components.starts(with: $0) }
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

    private func scheduleExternalReconciliation(for tab: WorkspaceTab) {
        let tabID = tab.id
        if var state = tabReconciliationStates[tabID] {
            state.hasPendingPass = true
            tabReconciliationStates[tabID] = state
            return
        }

        tabReconciliationGeneration &+= 1
        let token = tabReconciliationGeneration
        let task = Task { @MainActor [weak self, weak tab] in
            defer {
                if let self, self.tabReconciliationStates[tabID]?.token == token {
                    self.tabReconciliationStates[tabID] = nil
                }
            }
            while true {
                guard !Task.isCancelled,
                      let self,
                      let tab,
                      self.tabReconciliationStates[tabID]?.token == token,
                      self.tabs.contains(where: { $0.id == tabID }) else {
                    return
                }
                if let documentURL = tab.documentURL {
                    await self.reconcileExternalDocumentChange(for: tab, at: documentURL)
                } else if let previewURL = tab.previewURL {
                    await self.reconcileExternalPreviewChange(for: tab, at: previewURL)
                } else {
                    return
                }
                guard !Task.isCancelled,
                      self.tabReconciliationStates[tabID]?.token == token,
                      self.tabs.contains(where: { $0.id == tabID }) else {
                    return
                }
                guard var state = self.tabReconciliationStates[tabID], state.hasPendingPass else {
                    return
                }
                state.hasPendingPass = false
                self.tabReconciliationStates[tabID] = state
            }
        }
        tabReconciliationStates[tabID] = TabReconciliationState(
            token: token,
            task: task,
            hasPendingPass: false
        )
    }

    private func resetTab(_ tab: WorkspaceTab, to content: WorkspaceContent) {
        cancelTabReconciliation(for: tab.id)
        tab.reset(to: content)
    }

    private func cancelTabReconciliation(for tabID: UUID) {
        guard let state = tabReconciliationStates.removeValue(forKey: tabID) else { return }
        state.task.cancel()
    }

    private func cancelAllTabReconciliations() {
        let states = tabReconciliationStates.values
        tabReconciliationStates.removeAll()
        for state in states {
            state.task.cancel()
        }
    }

    func waitForTabReconciliationIdle() async {
        while !tabReconciliationStates.isEmpty {
            let tasks = tabReconciliationStates.values.map(\.task)
            for task in tasks {
                await task.value
            }
        }
    }

    private func reconcileExternalPreviewChange(for tab: WorkspaceTab, at url: URL) async {
        guard !Task.isCancelled, tab.previewURL == url else { return }
        let currentFingerprint = try? await documentIO.fingerprint(at: url)
        guard !Task.isCancelled, tab.previewURL == url else { return }
        if currentFingerprint != tab.previewFingerprint {
            tab.previewFingerprint = currentFingerprint
            tab.previewRevision += 1
            if tab.id == activeTab?.id {
                syncActiveTabProjection()
            }
        }
    }

    func waitForTreeRefreshIdle() async {
        await waitForTreeWork()
    }

    private func reconcileExternalDocumentChange(for tab: WorkspaceTab, at url: URL) async {
        if let activeWrite = tab.inFlightWriteTask {
            await activeWrite.value
        }
        guard !Task.isCancelled, tab.documentURL == url else { return }
        if tab.isDirty {
            let state = await documentIO.inspectExternalState(at: url, expectedFingerprint: tab.fingerprint)
            guard !Task.isCancelled, tab.documentURL == url else { return }
            if tab.externalDocumentState != state {
                tab.externalDocumentState = state
                if tab.id == activeTab?.id {
                    syncActiveTabProjection()
                }
            }
            if state.hasIssue {
                tab.cancelAutomaticSave()
            }
            return
        }
        do {
            let currentFingerprint = try await documentIO.fingerprint(at: url)
            guard !Task.isCancelled, tab.documentURL == url else { return }
            guard currentFingerprint != tab.fingerprint else {
                if tab.externalDocumentState != .synced {
                    tab.externalDocumentState = .synced
                    if tab.id == activeTab?.id {
                        syncActiveTabProjection()
                    }
                }
                return
            }
            _ = try await loadDocumentIntoTab(tab, at: url, requiresCleanMatchingDocument: true)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, tab.documentURL == url else { return }
            tab.externalDocumentState = DocumentIO.classifyExternalError(error)
            if tab.id == activeTab?.id {
                syncActiveTabProjection()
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
    case conflict(ExternalDocumentState)
}

private actor DocumentIOActor {
    private let testDelay: Duration?
    private let fingerprintObserver: (@Sendable (URL) -> Void)?

    init(
        testDelay: Duration? = nil,
        fingerprintObserver: (@Sendable (URL) -> Void)? = nil
    ) {
        self.testDelay = testDelay
        self.fingerprintObserver = fingerprintObserver
    }

    func fingerprint(at url: URL) throws -> FileFingerprint {
        fingerprintObserver?(url)
        return try FileFingerprint(url: url)
    }

    func inspectExternalState(at url: URL, expectedFingerprint: FileFingerprint?) -> ExternalDocumentState {
        let currentFingerprint: FileFingerprint
        do {
            currentFingerprint = try fingerprint(at: url)
        } catch {
            return DocumentIO.classifyExternalError(error)
        }
        guard currentFingerprint != expectedFingerprint else {
            return .synced
        }
        do {
            _ = try DocumentIO.readUTF8Text(at: url)
            return .modifiedOnDisk
        } catch {
            return DocumentIO.classifyExternalError(error)
        }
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
        let externalState = inspectExternalState(at: url, expectedFingerprint: expectedFingerprint)
        guard externalState == .synced else {
            return .conflict(externalState)
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        let updatedFingerprint = try FileFingerprint(url: url)
        return .written(updatedFingerprint)
    }
}
