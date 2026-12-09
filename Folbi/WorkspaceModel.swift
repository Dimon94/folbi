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

struct FileFingerprint: Equatable {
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

        let loaded = try Self.readChildren(of: url, fileManager: fileManager)
        children = loaded
        return loaded
    }

    func refreshLoadedChildren(recursively: Bool) -> Bool {
        guard let existingChildren = children,
              let diskChildren = try? Self.readChildren(of: url, fileManager: .default) else { return false }
        let existingByPath = Dictionary(uniqueKeysWithValues: existingChildren.map { ($0.url.path, $0) })
        let latestChildren = diskChildren.map { latest in
            guard let existing = existingByPath[latest.url.path], existing.isDirectory == latest.isDirectory else {
                return latest
            }
            return existing
        }
        var changed = existingChildren != latestChildren
        if changed {
            children = latestChildren
        }
        if recursively {
            for child in latestChildren where child.children != nil {
                if child.refreshLoadedChildren(recursively: true) {
                    changed = true
                }
            }
        }
        return changed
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

    private static func readChildren(of url: URL, fileManager: FileManager) throws -> [FileNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        )
        return try urls.map { childURL in
            let values = try childURL.resourceValues(forKeys: Set(keys))
            let followsAsDirectory = values.isDirectory == true && values.isSymbolicLink != true
            return FileNode(url: childURL, isDirectory: followsAsDirectory)
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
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

    private var savedText = ""
    private var fingerprint: FileFingerprint?
    private var pendingAutomaticSave: Task<Void, Never>?
    private var isApplyingDiskContent = false
    private var hasAttemptedLaunchRestoration = false
    private let recentFoldersStore: RecentFoldersStore
    private let watcher = FSEventsWatcher()

    init(recentFoldersStore: RecentFoldersStore = RecentFoldersStore()) {
        self.recentFoldersStore = recentFoldersStore
        recentFolders = recentFoldersStore.load()
    }

    func chooseFolder() {
        guard let url = chooseDirectory(title: "选择根文件夹", prompt: "打开") else { return }
        openRootFolder(url)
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
    func openRootFolder(_ url: URL, presentsError: Bool = true) -> Bool {
        guard confirmCanAbandonCurrentDocument() else { return false }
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
    func removeRootFolder(_ url: URL) -> Bool {
        let rootURL = url.standardizedFileURL
        guard let rootIndex = roots.firstIndex(where: { $0.url == rootURL }) else { return false }

        let rootComponents = rootURL.pathComponents
        if currentContent?.url.pathComponents.starts(with: rootComponents) == true {
            guard confirmCanAbandonCurrentDocument() else { return false }
            resetContent()
        }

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
        gitHistory = rootURL.flatMap { GitHistoryModel(rootFolderURL: $0) }
    }

    private func replaceRoots(with newRoots: [FileNode]) {
        let previousRootURL = activeRootURL(for: treeSelectionURL)
        roots = newRoots
        let rootURLs = newRoots.map(\.url)
        recentFoldersStore.saveRootFolderPaths(rootURLs.map(\.path))
        refreshGitHistory(previousRootURL: previousRootURL)
        treeRevision += 1
        let watchedURLs = rootURLs.map { $0.resolvingSymlinksInPath() }
        watcher.start(rootURLs: watchedURLs) { [weak self] changes in
            self?.handleFileSystemChange(changes, watchedURLs: watchedURLs)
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
    func openRecentFolder(at path: String, presentsError: Bool = true) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard Self.isExistingDirectory(url) else {
            if presentsError {
                presentError(FolbiError.notRegularFile, title: "无法打开文件夹")
            }
            recentFolders.remove(url)
            recentFoldersStore.save(recentFolders)
            return
        }
        guard !openRootFolder(url, presentsError: presentsError), !Self.isExistingDirectory(url) else { return }
        recentFolders.remove(url)
        recentFoldersStore.save(recentFolders)
    }

    /// OUT: 清空最近文件夹并立即持久化，不弹确认（spec #38 §5）。
    func clearRecentFolders() {
        recentFolders.clear()
        recentFoldersStore.save(recentFolders)
    }

    func restoreRootFoldersAtLaunch() {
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
        guard !openRootFolder(url, presentsError: false) else { return }
        recentFolders.remove(url)
        recentFoldersStore.save(recentFolders)
    }

    @discardableResult
    func openFile(at url: URL, presentsError: Bool = true) -> Bool {
        let standardizedURL = url.standardizedFileURL
        do {
            try validateOpenableFile(at: standardizedURL)
        } catch {
            if presentsError {
                presentError(error, title: "无法打开文件")
            }
            return false
        }

        let content = WorkspaceContent(fileURL: standardizedURL)
        switch content {
        case .document(let url):
            return openDocument(at: url, presentsError: presentsError)
        case .image, .readOnlyPreview:
            guard currentContent != content else { return true }
            guard confirmCanAbandonCurrentDocument() else { return false }
            resetContent(to: content)
            treeSelectionURL = content.url
            return true
        }
    }

    @discardableResult
    func openDocument(at url: URL, presentsError: Bool = true) -> Bool {
        let standardizedURL = url.standardizedFileURL
        guard standardizedURL != documentURL else { return true }
        guard confirmCanAbandonCurrentDocument() else { return false }

        do {
            try validateOpenableFile(at: standardizedURL)
            try loadDocument(at: standardizedURL)
            treeSelectionURL = standardizedURL
            return true
        } catch {
            if presentsError {
                presentError(error, title: "无法打开文件")
            }
            return false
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
    func save() -> Bool {
        cancelAutomaticSave()
        guard isDirty, let documentURL else { return true }
        if detectExternalConflict(at: documentURL) {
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
                    try loadDocument(at: documentURL)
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
            try writeDocument(at: documentURL)
            return true
        } catch {
            presentError(error, title: "保存失败")
            return false
        }
    }

    func confirmCanAbandonCurrentDocument() -> Bool {
        guard isDirty else { return true }
        if pendingAutomaticSave != nil, saveAutomatically() { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存对“\(documentDisplayName)”的修改吗？"
        alert.informativeText = "不保存会丢失当前修改。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "不保存")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return save()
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
                _ = openFile(at: newURL)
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
            guard !Task.isCancelled else { return }
            _ = self?.saveAutomatically()
        }
    }

    private func cancelAutomaticSave() {
        pendingAutomaticSave?.cancel()
        pendingAutomaticSave = nil
    }

    private func saveAutomatically() -> Bool {
        cancelAutomaticSave()
        guard isDirty, let documentURL, !detectExternalConflict(at: documentURL) else { return false }
        do {
            try writeDocument(at: documentURL)
            return true
        } catch {
            automaticSaveError = error.localizedDescription
            return false
        }
    }

    private func detectExternalConflict(at url: URL) -> Bool {
        if (try? FileFingerprint(url: url)) != fingerprint {
            hasExternalConflict = true
        }
        return hasExternalConflict
    }

    private func writeDocument(at url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
        fingerprint = try FileFingerprint(url: url)
        savedText = text
        isDirty = false
        hasExternalConflict = false
        automaticSaveError = nil
    }

    private func loadDocument(at url: URL) throws {
        let loadedFingerprint = try FileFingerprint(url: url)
        let loadedText = try DocumentIO.readUTF8Text(at: url)
        cancelAutomaticSave()
        if documentURL != url || text != loadedText {
            documentRevision += 1
        }
        isApplyingDiskContent = true
        text = loadedText
        isApplyingDiskContent = false
        savedText = loadedText
        currentContent = .document(url)
        fingerprint = loadedFingerprint
        isDirty = false
        hasExternalConflict = false
        automaticSaveError = nil
    }

    private func resetContent(to content: WorkspaceContent? = nil) {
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

    private func handleFileSystemChange(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        refreshFileTree(changes, watchedURLs: watchedURLs)

        guard let documentURL else { return }
        do {
            let currentFingerprint = try FileFingerprint(url: documentURL)
            guard currentFingerprint != fingerprint else { return }
            if isDirty {
                hasExternalConflict = true
            } else {
                try loadDocument(at: documentURL)
            }
        } catch {
            hasExternalConflict = true
        }
    }

    private func refreshFileTree(_ changes: DirectoryChanges, watchedURLs: [URL]) {
        var targets: [FileNode: DirectoryChanges.Scope] = [:]
        switch changes {
        case .allRoots:
            for root in roots {
                targets[root] = .subtree
            }
        case .directories(let directories):
            let watchedRoots = zip(roots, watchedURLs).map { ($0, $1.pathComponents) }
            for (path, scope) in directories {
                let components = URL(fileURLWithPath: path, isDirectory: true)
                    .resolvingSymlinksInPath().pathComponents
                for (root, rootPath) in watchedRoots {
                    if components.starts(with: rootPath),
                       let node = root.loadedNode(relativePath: components.dropFirst(rootPath.count)) {
                        targets[node] = targets[node] == .subtree ? .subtree : scope
                    } else if scope == .subtree, rootPath.starts(with: components) {
                        targets[root] = .subtree
                    }
                }
            }
        }

        var changed = false
        for (node, scope) in targets {
            if node.refreshLoadedChildren(recursively: scope == .subtree) {
                changed = true
            }
        }
        if changed {
            treeRevision += 1
        }
    }
}

private enum DirectoryChanges {
    enum Scope {
        case children
        case subtree
    }

    case directories([String: Scope])
    case allRoots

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
