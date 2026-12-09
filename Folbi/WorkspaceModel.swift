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
        }
    }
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

        let loaded = try Self.readChildren(of: url, fileManager: fileManager)
        children = loaded
        return loaded
    }

    func refreshLoadedChildren(recursively: Bool) -> Bool {
        guard children != nil,
              let diskEntries = try? Self.readEntrySnapshots(of: url, fileManager: .default) else { return false }
        var changed = reconcileChildren(with: diskEntries)
        if recursively, let latestChildren = children {
            for child in latestChildren where child.children != nil {
                if child.refreshLoadedChildren(recursively: true) {
                    changed = true
                }
            }
        }
        return changed
    }

    func reconcileChildren(with entries: [DirectoryEntrySnapshot]) -> Bool {
        guard let existingChildren = children else { return false }
        if existingChildren.count == entries.count,
           zip(existingChildren, entries).allSatisfy({ $0.url.path == $1.url.path && $0.isDirectory == $1.isDirectory }) {
            return false
        }
        let existingByPath = Dictionary(uniqueKeysWithValues: existingChildren.map { ($0.url.path, $0) })
        let latestChildren = entries.map { entry in
            guard let existing = existingByPath[entry.url.path], existing.isDirectory == entry.isDirectory else {
                return FileNode(url: entry.url, isDirectory: entry.isDirectory)
            }
            return existing
        }
        guard existingChildren != latestChildren else { return false }
        children = latestChildren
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

    static func readEntrySnapshots(of url: URL, fileManager: FileManager = .default) throws -> [DirectoryEntrySnapshot] {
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

    private static func readChildren(of url: URL, fileManager: FileManager) throws -> [FileNode] {
        try readEntrySnapshots(of: url, fileManager: fileManager).map {
            FileNode(url: $0.url, isDirectory: $0.isDirectory)
        }
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    static let shared = WorkspaceModel()

    @Published private(set) var roots: [FileNode] = []
    @Published private(set) var recentFolders: RecentFolderList
    @Published private(set) var gitHistory: GitHistoryModel?
    @Published private(set) var treeRevision = 0
    @Published var treeSelectionURL: URL? {
        didSet {
            refreshGitHistory(previousRootURL: activeRootURL(for: oldValue))
        }
    }
    @Published private(set) var currentContent: WorkspaceContent?
    @Published private(set) var documentRevision = 0
    @Published private(set) var isDirty = false
    @Published private(set) var hasExternalConflict = false
    @Published private(set) var automaticSaveError: String?
    @Published var selectedTheme = EditorThemeName.default
    @Published var text = "" {
        didSet {
            guard !isApplyingDiskContent else { return }
            isDirty = text != savedText
            scheduleAutomaticSave()
        }
    }

    var documentURL: URL? {
        guard case .document(let url) = currentContent else { return nil }
        return url
    }

    var documentDisplayName: String {
        documentURL?.lastPathComponent ?? "未选择文件"
    }

    var hasActiveWrite: Bool {
        inFlightWriteTask != nil
    }

    private var savedText = ""
    private var fingerprint: FileFingerprint?
    private var pendingAutomaticSave: Task<Void, Never>?
    private var inFlightWriteTask: Task<Void, Never>?
    private var pendingLoadTask: Task<DocumentLoadResult, Error>?
    private var loadGeneration: UInt64 = 0
    private var treeRefreshGeneration: UInt64 = 0
    private var activeTreeRefreshTask: Task<Void, Never>?
    private var pendingTreeRefresh: PendingTreeRefresh?
    private var isApplyingDiskContent = false
    private var hasAttemptedLaunchRestoration = false
    private let recentFoldersStore: RecentFoldersStore
    private let documentIO: DocumentIOActor
    private let directoryScanner: DirectoryScannerActor
    private let watcher = FSEventsWatcher()

    init(
        recentFoldersStore: RecentFoldersStore = RecentFoldersStore(),
        documentIODelay: Duration? = nil,
        directoryScanDelay: Duration? = nil,
        directoryEntryReader: @escaping @Sendable (URL) throws -> [DirectoryEntrySnapshot] = {
            try FileNode.readEntrySnapshots(of: $0, fileManager: .default)
        }
    ) {
        self.recentFoldersStore = recentFoldersStore
        self.documentIO = DocumentIOActor(testDelay: documentIODelay)
        self.directoryScanner = DirectoryScannerActor(
            testDelay: directoryScanDelay,
            readEntries: directoryEntryReader
        )
        recentFolders = recentFoldersStore.load()
    }

    func chooseFolder() {
        guard let url = chooseDirectory(title: "选择根文件夹", prompt: "打开") else { return }
        Task {
            await openRootFolder(url)
        }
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
                presentError(FolbiError.notRegularFile, title: "无法打开文件夹")
            }
            return false
        }

        let root = FileNode(url: url, isDirectory: true)
        replaceRoots(with: [root])
        treeSelectionURL = root.url
        resetContent()
        recordRecentFolder(root.url)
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
        if treeSelectionURL?.pathComponents.starts(with: rootComponents) == true {
            treeSelectionURL = nil
        }
        var remainingRoots = roots
        remainingRoots.remove(at: rootIndex)
        replaceRoots(with: remainingRoots)
        return true
    }

    func root(containing url: URL) -> FileNode? {
        guard url.isFileURL else { return nil }
        let components = url.standardizedFileURL.pathComponents
        return roots.first { components.starts(with: $0.url.pathComponents) }
    }

    private func activeRootURL(for selection: URL?) -> URL? {
        selection.flatMap { root(containing: $0) }?.url ?? roots.first?.url
    }

    private func refreshGitHistory(previousRootURL: URL?) {
        let rootURL = activeRootURL(for: treeSelectionURL)
        guard rootURL != previousRootURL else { return }
        gitHistory?.cancelPendingTasks()
        gitHistory = rootURL.flatMap { GitHistoryModel(rootFolderURL: $0) }
    }

    private func replaceRoots(with newRoots: [FileNode]) {
        let previousRootURL = activeRootURL(for: treeSelectionURL)
        treeRefreshGeneration &+= 1
        activeTreeRefreshTask?.cancel()
        activeTreeRefreshTask = nil
        pendingTreeRefresh = nil
        roots = newRoots
        let rootURLs = newRoots.map(\.url)
        recentFoldersStore.saveRootFolderPaths(rootURLs.map(\.path))
        refreshGitHistory(previousRootURL: previousRootURL)
        treeRevision += 1
        let watchedURLs = rootURLs.map { $0.resolvingSymlinksInPath() }
        let refreshGeneration = treeRefreshGeneration
        watcher.start(rootURLs: watchedURLs) { [weak self] changes in
            guard let self, self.treeRefreshGeneration == refreshGeneration else { return }
            self.handleFileSystemChange(changes, watchedURLs: watchedURLs)
        }
    }

    private func recordRecentFolder(_ url: URL) {
        recentFolders.record(url)
        recentFoldersStore.save(recentFolders)
    }

    /// IN: 最近文件夹列表中的路径（File 菜单「打开最近」点选入口，spec #38 §5/§6）。
    /// OUT: 路径有效时走 openRootFolder 统一链路（含未保存修改确认）；
    ///      失效时弹「无法打开文件夹」、移除该条并持久化，当前工作区不变，同一条不弹第二次。
    /// PARAM: presentsError 为 false 时只抑制失效弹框，供测试与静默场景使用。
    /// NOTE: 先判失效再进入打开链路，失效条目不触发未保存修改确认；
    ///      确认停留期间路径失效的，openRootFolder 弹框后在此补做移除。
    func openRecentFolder(at path: String, presentsError: Bool = true) async {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard Self.isExistingDirectory(url) else {
            if presentsError {
                presentError(FolbiError.notRegularFile, title: "无法打开文件夹")
            }
            recentFolders.remove(url)
            recentFoldersStore.save(recentFolders)
            return
        }
        let opened = await openRootFolder(url, presentsError: presentsError)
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
    func openFile(at url: URL) async -> Bool {
        let content = WorkspaceContent(fileURL: url.standardizedFileURL)
        switch content {
        case .document(let url):
            return await openDocument(at: url)
        case .image, .readOnlyPreview:
            if currentContent == content {
                cancelPendingLoad()
                return true
            }
            guard await confirmCanAbandonCurrentDocument() else { return false }
            resetContent(to: content)
            treeSelectionURL = content.url
            return true
        }
    }

    @discardableResult
    func openDocument(at url: URL) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        if standardizedURL == documentURL {
            cancelPendingLoad()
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
            presentError(error, title: "无法打开文件")
            return false
        }
    }

    @discardableResult
    func save() async -> Bool {
        cancelAutomaticSave()
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        guard isDirty, let documentURL else { return true }
        if await detectExternalConflict(at: documentURL) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "磁盘内容已经变化"
            alert.informativeText = "选择覆盖磁盘版本、重新载入磁盘内容，或取消。"
            alert.addButton(withTitle: "覆盖磁盘")
            alert.addButton(withTitle: "重新载入")
            alert.addButton(withTitle: "取消")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                break
            case .alertSecondButtonReturn:
                do {
                    _ = try await loadDocument(at: documentURL)
                    return true
                } catch {
                    presentError(error, title: "重新载入失败")
                    return false
                }
            default:
                return false
            }
        }

        do {
            try await writeDocument(at: documentURL)
            return true
        } catch {
            presentError(error, title: "保存失败")
            return false
        }
    }

    func confirmCanAbandonCurrentDocument() async -> Bool {
        if let activeWrite = inFlightWriteTask {
            await activeWrite.value
        }
        while isDirty, pendingAutomaticSave != nil {
            let saved = await saveAutomatically()
            if !saved { break }
        }
        guard isDirty else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存对“\(documentDisplayName)”的修改吗？"
        alert.informativeText = "不保存会丢失当前修改。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "不保存")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return await save()
        case .alertSecondButtonReturn:
            return true
        default:
            return false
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

            root.loadedNode(at: parentURL)?.invalidateChildren()
            treeRevision += 1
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

    var canModifySelectedTreeItem: Bool {
        guard let selectedURL = treeSelectionURL else { return false }
        return canModifyItem(at: selectedURL)
    }

    func canModifyItem(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let components = url.standardizedFileURL.pathComponents
        guard let owningRoot = roots.first(where: { components.starts(with: $0.url.pathComponents) }) else {
            return false
        }
        return components != owningRoot.url.pathComponents
    }

    @discardableResult
    func renameItem(at itemURL: URL? = nil) async -> Bool {
        guard let targetURL = (itemURL ?? treeSelectionURL)?.standardizedFileURL,
              canModifyItem(at: targetURL) else { return false }

        let originalName = targetURL.lastPathComponent
        let values = try? targetURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true

        let alert = NSAlert()
        alert.messageText = "重命名"
        alert.informativeText = "输入新名称。"
        alert.addButton(withTitle: "重命名")
        alert.addButton(withTitle: "取消")
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        nameField.stringValue = originalName
        alert.accessoryView = nameField
        alert.window.initialFirstResponder = nameField
        let selectionRange = Self.renameSelectionRange(for: originalName, isDirectory: isDirectory)
        Task { @MainActor in
            nameField.currentEditor()?.selectedRange = selectionRange
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        return await performRenameItem(at: targetURL, to: nameField.stringValue, presentsError: true)
    }

    @discardableResult
    func performRenameItem(at itemURL: URL, to newName: String, presentsError: Bool = true) async -> Bool {
        let sourceURL = itemURL.standardizedFileURL
        guard let root = root(containing: sourceURL),
              canModifyItem(at: sourceURL) else { return false }

        do {
            try DocumentIO.validateNewItemName(newName)
            if newName == sourceURL.lastPathComponent {
                return true
            }

            if let activeWrite = inFlightWriteTask {
                await activeWrite.value
            }

            let destinationURL = try Self.moveItemOnDisk(from: sourceURL, toNewName: newName)

            if let currentContent,
               let remappedContentURL = Self.remappedURL(currentContent.url, from: sourceURL, to: destinationURL) {
                switch currentContent {
                case .document:
                    self.currentContent = .document(remappedContentURL)
                    if let updatedFingerprint = try? FileFingerprint(url: remappedContentURL) {
                        self.fingerprint = updatedFingerprint
                    }
                case .image, .readOnlyPreview:
                    self.currentContent = WorkspaceContent(fileURL: remappedContentURL)
                }
            }

            if let selectedURL = treeSelectionURL,
               let remappedSelectionURL = Self.remappedURL(selectedURL, from: sourceURL, to: destinationURL) {
                treeSelectionURL = remappedSelectionURL
            }

            let parentURL = sourceURL.deletingLastPathComponent()
            root.loadedNode(at: parentURL)?.invalidateChildren()
            treeRevision += 1
            return true
        } catch {
            if presentsError {
                presentError(error, title: "无法重命名")
            }
            return false
        }
    }

    @discardableResult
    func trashItem(at itemURL: URL? = nil) async -> Bool {
        guard let targetURL = (itemURL ?? treeSelectionURL)?.standardizedFileURL,
              canModifyItem(at: targetURL) else { return false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "将“\(targetURL.lastPathComponent)”移到废纸篓吗？"
        alert.informativeText = "你可以在废纸篓中恢复此项目。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        return await performTrashItem(at: targetURL, presentsError: true)
    }

    @discardableResult
    func performTrashItem(at itemURL: URL, presentsError: Bool = true) async -> Bool {
        let targetURL = itemURL.standardizedFileURL
        guard let root = root(containing: targetURL),
              canModifyItem(at: targetURL) else { return false }

        let targetComponents = targetURL.pathComponents
        let affectsCurrentContent = currentContent?.url.pathComponents.starts(with: targetComponents) == true
        if affectsCurrentContent {
            guard await confirmCanAbandonCurrentDocument() else { return false }
        }

        do {
            try FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
        } catch {
            if presentsError {
                presentError(error, title: "无法移到废纸篓")
            }
            return false
        }

        if affectsCurrentContent {
            resetContent()
        }
        if treeSelectionURL?.pathComponents.starts(with: targetComponents) == true {
            treeSelectionURL = nil
        }

        let parentURL = targetURL.deletingLastPathComponent()
        root.loadedNode(at: parentURL)?.invalidateChildren()
        treeRevision += 1
        return true
    }

    nonisolated static func renameSelectionRange(for name: String, isDirectory: Bool) -> NSRange {
        let nsName = name as NSString
        let fullRange = NSRange(location: 0, length: nsName.length)
        guard !isDirectory else { return fullRange }
        let dotRange = nsName.range(of: ".", options: .backwards)
        guard dotRange.location != NSNotFound,
              dotRange.location > 0,
              dotRange.location < nsName.length - 1 else {
            return fullRange
        }
        return NSRange(location: 0, length: dotRange.location)
    }

    nonisolated static func remappedURL(_ url: URL, from oldBaseURL: URL, to newBaseURL: URL) -> URL? {
        let standardizedURL = url.standardizedFileURL
        let oldComponents = oldBaseURL.standardizedFileURL.pathComponents
        let urlComponents = standardizedURL.pathComponents
        guard urlComponents.starts(with: oldComponents) else { return nil }
        let remainder = Array(urlComponents.dropFirst(oldComponents.count))
        guard !remainder.isEmpty else {
            return newBaseURL.standardizedFileURL
        }
        var result = newBaseURL.standardizedFileURL
        for (index, component) in remainder.enumerated() {
            let isLast = index == remainder.count - 1
            result.appendPathComponent(component, isDirectory: isLast ? standardizedURL.hasDirectoryPath : true)
        }
        return result.standardizedFileURL
    }

    nonisolated static func moveItemOnDisk(from sourceURL: URL, toNewName newName: String) throws -> URL {
        try DocumentIO.validateNewItemName(newName)
        let standardizedSource = sourceURL.standardizedFileURL
        var sourceInfo = stat()
        guard lstat(standardizedSource.path, &sourceInfo) == 0 else {
            throw posixError(errno)
        }
        let values = try? standardizedSource.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true
        let parentURL = standardizedSource.deletingLastPathComponent()
        let destinationURL = parentURL.appendingPathComponent(newName, isDirectory: isDirectory).standardizedFileURL

        var destinationInfo = stat()
        if lstat(destinationURL.path, &destinationInfo) == 0 {
            let isSameFile = sourceInfo.st_dev == destinationInfo.st_dev
                && sourceInfo.st_ino == destinationInfo.st_ino
            if !isSameFile || standardizedSource.lastPathComponent == newName {
                throw FolbiError.itemAlreadyExists
            }
        } else {
            let lstatError = errno
            if lstatError != ENOENT {
                throw posixError(lstatError)
            }
        }

        do {
            try FileManager.default.moveItem(at: standardizedSource, to: destinationURL)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw FolbiError.itemAlreadyExists
        } catch let error as POSIXError where error.code == .EEXIST {
            throw FolbiError.itemAlreadyExists
        }
        return destinationURL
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

    func presentError(_ error: Error, title: String) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.runModal()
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
        isDirty = text != savedText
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
        }
        scheduleFileTreeRefresh(changes, watchedURLs: watchedURLs)
    }

    func waitForTreeRefreshIdle() async {
        while let task = activeTreeRefreshTask {
            await task.value
        }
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

    private func scheduleFileTreeRefresh(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        guard !roots.isEmpty else { return }
        if activeTreeRefreshTask != nil {
            if var pending = pendingTreeRefresh {
                pending.changes = pending.changes.merged(with: changes)
                pending.watchedURLs = watchedURLs
                pendingTreeRefresh = pending
            } else {
                pendingTreeRefresh = PendingTreeRefresh(changes: changes, watchedURLs: watchedURLs)
            }
            return
        }
        startFileTreeRefresh(changes, watchedURLs: watchedURLs)
    }

    private func startFileTreeRefresh(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        let generation = treeRefreshGeneration
        let watchedRoots = zip(roots, watchedURLs).map { root, watchedURL in
            WatchedRootSnapshot(
                watchedPathComponents: watchedURL.pathComponents,
                root: LoadedDirectorySnapshot(node: root)
            )
        }
        let scanner = directoryScanner
        activeTreeRefreshTask = Task { @MainActor [weak self] in
            let snapshots = await scanner.scan(changes: changes, watchedRoots: watchedRoots)
            guard let self else { return }
            guard !Task.isCancelled, self.treeRefreshGeneration == generation else { return }
            self.applyFileTreeSnapshots(snapshots)
            self.activeTreeRefreshTask = nil
            if let pending = self.pendingTreeRefresh {
                self.pendingTreeRefresh = nil
                self.startFileTreeRefresh(pending.changes, watchedURLs: pending.watchedURLs)
            }
        }
    }

    private func applyFileTreeSnapshots(_ snapshots: [URL: [DirectoryEntrySnapshot]]) {
        guard !snapshots.isEmpty else { return }
        var changed = false
        for root in roots {
            if applyFileTreeSnapshots(snapshots, to: root) {
                changed = true
            }
        }
        if changed {
            treeRevision += 1
        }
    }

    private func applyFileTreeSnapshots(
        _ snapshots: [URL: [DirectoryEntrySnapshot]],
        to node: FileNode
    ) -> Bool {
        guard node.children != nil else { return false }
        var changed = false
        if let entries = snapshots[node.url], node.reconcileChildren(with: entries) {
            changed = true
        }
        if let children = node.children {
            for child in children where child.children != nil {
                if applyFileTreeSnapshots(snapshots, to: child) {
                    changed = true
                }
            }
        }
        return changed
    }
}

enum DirectoryChanges: Sendable {
    enum Scope: Sendable {
        case children
        case subtree
    }

    case directories([String: Scope])
    case allRoots

    func merged(with other: DirectoryChanges) -> DirectoryChanges {
        switch (self, other) {
        case (.allRoots, _), (_, .allRoots):
            return .allRoots
        case (.directories(var lhs), .directories(let rhs)):
            for (path, scope) in rhs {
                if lhs[path] != .subtree {
                    lhs[path] = scope
                }
            }
            return .directories(lhs)
        }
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
        return DocumentLoadResult(text: loadedText, fingerprint: loadedFingerprint)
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

private struct PendingTreeRefresh {
    var changes: DirectoryChanges
    var watchedURLs: [URL]
}

private struct LoadedDirectorySnapshot: Sendable {
    let url: URL
    let name: String
    let isLoaded: Bool
    let loadedSubdirectories: [LoadedDirectorySnapshot]

    init(node: FileNode) {
        self.url = node.url
        self.name = node.name
        if let children = node.children {
            self.isLoaded = true
            self.loadedSubdirectories = children.compactMap { child in
                guard child.children != nil else { return nil }
                return LoadedDirectorySnapshot(node: child)
            }
        } else {
            self.isLoaded = false
            self.loadedSubdirectories = []
        }
    }

    func loadedNode(relativePath: ArraySlice<String>) -> LoadedDirectorySnapshot? {
        var node = self
        for component in relativePath {
            guard let child = node.loadedSubdirectories.first(where: { $0.name == component }) else {
                return nil
            }
            node = child
        }
        return node
    }
}

private struct WatchedRootSnapshot: Sendable {
    let watchedPathComponents: [String]
    let root: LoadedDirectorySnapshot
}

private actor DirectoryScannerActor {
    private let testDelay: Duration?
    private let readEntries: @Sendable (URL) throws -> [DirectoryEntrySnapshot]

    init(
        testDelay: Duration? = nil,
        readEntries: @escaping @Sendable (URL) throws -> [DirectoryEntrySnapshot]
    ) {
        self.testDelay = testDelay
        self.readEntries = readEntries
    }

    func scan(
        changes: DirectoryChanges,
        watchedRoots: [WatchedRootSnapshot]
    ) async -> [URL: [DirectoryEntrySnapshot]] {
        if let testDelay {
            try? await Task.sleep(for: testDelay)
        }
        guard !Task.isCancelled else { return [:] }
        let reader = readEntries
        return autoreleasepool {
            let targetURLs = Self.resolveTargetDirectoryURLs(changes: changes, watchedRoots: watchedRoots)
            guard !targetURLs.isEmpty else { return [:] }
            var snapshots: [URL: [DirectoryEntrySnapshot]] = [:]
            snapshots.reserveCapacity(targetURLs.count)
            for url in targetURLs {
                if Task.isCancelled { return [:] }
                if let entries = try? reader(url) {
                    snapshots[url] = entries
                }
            }
            return snapshots
        }
    }

    private static func resolveTargetDirectoryURLs(
        changes: DirectoryChanges,
        watchedRoots: [WatchedRootSnapshot]
    ) -> [URL] {
        var urls: [URL] = []
        var seen: Set<URL> = []
        switch changes {
        case .allRoots:
            for watchedRoot in watchedRoots {
                collectLoadedDirectoryURLs(
                    from: watchedRoot.root,
                    recursively: true,
                    into: &urls,
                    seen: &seen
                )
            }
        case .directories(let directories):
            var targetScopes: [URL: (node: LoadedDirectorySnapshot, scope: DirectoryChanges.Scope)] = [:]
            for (path, scope) in directories {
                if Task.isCancelled { return [] }
                let components = URL(fileURLWithPath: path, isDirectory: true)
                    .resolvingSymlinksInPath().pathComponents
                for watchedRoot in watchedRoots {
                    let rootPath = watchedRoot.watchedPathComponents
                    if components.starts(with: rootPath),
                       let node = watchedRoot.root.loadedNode(relativePath: components.dropFirst(rootPath.count)) {
                        let existingScope = targetScopes[node.url]?.scope
                        targetScopes[node.url] = (node, existingScope == .subtree ? .subtree : scope)
                    } else if scope == .subtree, rootPath.starts(with: components) {
                        targetScopes[watchedRoot.root.url] = (watchedRoot.root, .subtree)
                    }
                }
            }
            for (_, target) in targetScopes {
                collectLoadedDirectoryURLs(
                    from: target.node,
                    recursively: target.scope == .subtree,
                    into: &urls,
                    seen: &seen
                )
            }
        }
        return urls
    }

    private static func collectLoadedDirectoryURLs(
        from node: LoadedDirectorySnapshot,
        recursively: Bool,
        into urls: inout [URL],
        seen: inout Set<URL>
    ) {
        guard node.isLoaded else { return }
        if seen.insert(node.url).inserted {
            urls.append(node.url)
        }
        if recursively {
            for child in node.loadedSubdirectories {
                collectLoadedDirectoryURLs(from: child, recursively: true, into: &urls, seen: &seen)
            }
        }
    }
}
