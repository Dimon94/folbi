import XCTest
@testable import Folbi

final class RecentFolderListTests: XCTestCase {
    func testRecordMovesPathToFrontDeduplicatesAndKeepsTen() {
        var list = RecentFolderList()

        for index in 0...10 {
            list.record(URL(fileURLWithPath: "/folder-\(index)", isDirectory: true))
        }
        list.record(URL(fileURLWithPath: "/folder-5/", isDirectory: true))

        XCTAssertEqual(list.paths.count, 10)
        XCTAssertEqual(URL(fileURLWithPath: list.paths[0]).lastPathComponent, "folder-5")
        XCTAssertEqual(list.paths.filter { URL(fileURLWithPath: $0).lastPathComponent == "folder-5" }.count, 1)
        XCTAssertFalse(list.paths.contains { URL(fileURLWithPath: $0).lastPathComponent == "folder-0" })
    }

    func testNormalizesTrailingSlashAndSymbolicLinkBeforeDeduplicating() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        var list = RecentFolderList()

        list.record(target)
        list.record(URL(fileURLWithPath: link.path + "/", isDirectory: true))

        XCTAssertEqual(list.paths, [target.standardizedFileURL.resolvingSymlinksInPath().path])
    }

    func testMenuItemsExposeFolderNameAndFullPathInStoredOrder() {
        let list = RecentFolderList(paths: ["/Users/demo/alpha", "/Users/demo/beta"])

        let items = list.menuItems

        XCTAssertEqual(items.map(\.displayName), ["alpha", "beta"])
        XCTAssertEqual(items.map(\.path), list.paths)
    }

    func testRemoveAndClear() {
        let first = URL(fileURLWithPath: "/first", isDirectory: true)
        let second = URL(fileURLWithPath: "/second", isDirectory: true)
        var list = RecentFolderList(paths: [first.path, second.path])

        list.remove(first)
        XCTAssertEqual(list.paths, [second.path])

        list.clear()
        XCTAssertTrue(list.isEmpty)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}

final class RecentFoldersStoreTests: XCTestCase {
    func testRoundTripAndMissingValue() {
        let defaults = makeUserDefaults()
        let store = RecentFoldersStore(userDefaults: defaults)
        let list = RecentFolderList(paths: ["/first", "/second"])

        XCTAssertEqual(store.load(), RecentFolderList())
        store.save(list)

        XCTAssertEqual(store.load(), list)
        XCTAssertEqual(defaults.stringArray(forKey: "recentFolderPaths"), list.paths)
    }

    func testRootFolderPathsKeepOrderAndDistinguishMissingFromEmpty() {
        let defaults = makeUserDefaults()
        let store = RecentFoldersStore(userDefaults: defaults)
        let recent = RecentFolderList(paths: ["/recent"])
        let roots = (0...10).map { "/root-\($0)" }
        store.save(recent)

        XCTAssertNil(store.loadRootFolderPaths())
        store.saveRootFolderPaths(roots)
        XCTAssertEqual(RecentFoldersStore(userDefaults: defaults).loadRootFolderPaths(), roots)
        XCTAssertEqual(defaults.stringArray(forKey: "rootFolderPaths"), roots)

        store.saveRootFolderPaths([])
        XCTAssertEqual(store.loadRootFolderPaths(), [])
        XCTAssertEqual(store.load(), recent)
    }

    func testCorruptValueLoadsAsEmptyList() {
        let defaults = makeUserDefaults()
        defaults.set("not-an-array", forKey: "recentFolderPaths")

        XCTAssertEqual(RecentFoldersStore(userDefaults: defaults).load(), RecentFolderList())

        defaults.set(["/valid", ""], forKey: "recentFolderPaths")
        XCTAssertEqual(RecentFoldersStore(userDefaults: defaults).load(), RecentFolderList())

        defaults.set(["relative"], forKey: "recentFolderPaths")
        XCTAssertEqual(RecentFoldersStore(userDefaults: defaults).load(), RecentFolderList())
    }

    private func makeUserDefaults() -> UserDefaults {
        let suiteName = "RecentFoldersTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}

@MainActor
final class WorkspaceModelRecentFoldersTests: XCTestCase {
    func testSuccessfulOpenRecordsFolderButFailedOpenDoesNot() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try Data().write(to: file)
        let store = makeStore()
        let model = WorkspaceModel(recentFoldersStore: store)

        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedFile = await model.openRootFolder(file, presentsError: false)
        XCTAssertFalse(openedFile)

        XCTAssertEqual(model.recentFolders.paths, [root.standardizedFileURL.resolvingSymlinksInPath().path])
        XCTAssertEqual(store.load(), model.recentFolders)
    }

    func testOpenRecentFolderWithValidPathOpensFolderAndMovesItToFront() async throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let model = makeModel(paths: [first.path, second.path])

        await model.openRecentFolder(at: second.path, presentsError: false)

        XCTAssertEqual(model.roots.map(\.url), [second.standardizedFileURL])
        XCTAssertEqual(model.recentFolders.paths.first, second.standardizedFileURL.resolvingSymlinksInPath().path)
    }

    func testOpenRecentFolderWithInvalidPathRemovesEntryAndKeepsWorkspace() async throws {
        let current = try makeTemporaryDirectory()
        let surviving = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: current)
            try? FileManager.default.removeItem(at: surviving)
        }
        // 失效两种形态：路径不存在；路径存在但不再是目录（spec #38 §6）。
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let regularFile = current.appendingPathComponent("regular.txt")
        try Data().write(to: regularFile)
        let store = makeStore(paths: [missing.path, regularFile.path, surviving.path])
        let model = WorkspaceModel(recentFoldersStore: store)
        let openedCurrent = await model.openRootFolder(current, presentsError: false)
        XCTAssertTrue(openedCurrent)

        await model.openRecentFolder(at: missing.path, presentsError: false)
        await model.openRecentFolder(at: regularFile.path, presentsError: false)

        XCTAssertEqual(model.roots.map(\.url), [current.standardizedFileURL])
        XCTAssertEqual(model.recentFolders.paths, RecentFolderList(paths: [current.path, surviving.path]).paths)
        XCTAssertEqual(store.load(), model.recentFolders)
    }

    func testClearRecentFoldersEmptiesListAndPersists() throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(paths: [folder.path])
        let model = WorkspaceModel(recentFoldersStore: store)

        model.clearRecentFolders()

        XCTAssertEqual(model.recentFolders, RecentFolderList())
        XCTAssertEqual(store.load(), RecentFolderList())
    }

    func testLaunchRestorationPrefersStoredRootWithoutReorderingRecentFolders() async throws {
        let first = try makeTemporaryDirectory()
        let second = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let store = makeStore(paths: [first.path, second.path])
        store.saveRootFolderPaths([second.path])
        let model = WorkspaceModel(recentFoldersStore: store)

        await model.restoreRootFoldersAtLaunch()

        XCTAssertEqual(model.roots.map(\.url), [second.standardizedFileURL])
        XCTAssertEqual(model.recentFolders.paths, RecentFolderList(paths: [first.path, second.path]).paths)
    }

    func testLaunchRestorationRemovesInvalidFirstFolderWithoutTryingSecond() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let validSecond = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: validSecond) }
        let store = makeStore(paths: [missing.path, validSecond.path])
        let model = WorkspaceModel(recentFoldersStore: store)

        await model.restoreRootFoldersAtLaunch()
        await model.restoreRootFoldersAtLaunch()

        XCTAssertTrue(model.roots.isEmpty)
        XCTAssertEqual(model.recentFolders.paths, RecentFolderList(paths: [validSecond.path]).paths)
        XCTAssertEqual(store.load(), model.recentFolders)
    }

    func testLaunchRestorationWithStoredEmptySetDoesNotReopenRecentFolder() async throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(paths: [folder.path])
        store.saveRootFolderPaths([])
        let model = WorkspaceModel(recentFoldersStore: store)

        await model.restoreRootFoldersAtLaunch()

        XCTAssertTrue(model.roots.isEmpty)
        XCTAssertEqual(store.loadRootFolderPaths(), [])
        XCTAssertEqual(model.recentFolders.paths, RecentFolderList(paths: [folder.path]).paths)
    }

    func testOpenRecentFolderWithInvalidPathPresentsInvalidRootFolderWithoutMultiRootPrompt() async throws {
        let first = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let second = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let regularFile = first.appendingPathComponent("regular.txt")
        try Data().write(to: regularFile)
        let store = makeStore(paths: [missing.path, regularFile.path])
        var presented: [(FolbiError?, String)] = []
        var confirmCount = 0
        let model = WorkspaceModel(
            recentFoldersStore: store,
            errorPresenter: { error, title in
                presented.append((error as? FolbiError, title))
            },
            multiRootOpenConfirmer: { _, _ in
                confirmCount += 1
                return .cancel
            }
        )
        let openedFirst = await model.openRootFolder(first, presentsError: false)
        XCTAssertTrue(openedFirst)
        XCTAssertTrue(model.addRootFolder(second, presentsError: false))

        await model.openRecentFolder(at: missing.path, presentsError: true)
        await model.openRecentFolder(at: regularFile.path, presentsError: true)

        XCTAssertEqual(confirmCount, 0)
        XCTAssertEqual(presented.count, 2)
        XCTAssertEqual(presented[0].0, .invalidRootFolder(URL(fileURLWithPath: missing.path, isDirectory: true)))
        XCTAssertEqual(presented[0].1, "无法打开文件夹")
        XCTAssertEqual(presented[1].0, .invalidRootFolder(URL(fileURLWithPath: regularFile.path, isDirectory: true)))
        XCTAssertEqual(presented[1].1, "无法打开文件夹")
        XCTAssertEqual(model.roots.map(\.url), [first, second])
        XCTAssertFalse(model.recentFolders.paths.contains(missing.path))
        XCTAssertFalse(model.recentFolders.paths.contains(regularFile.path))
    }

    func testOpenRecentFolderWithMultipleRootsRoutesConfirmationChoice() async throws {
        let a = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let b = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let c = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let d = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.removeItem(at: c)
            try? FileManager.default.removeItem(at: d)
        }
        let store = makeStore(paths: [c.path, d.path])
        var nextChoice: MultiRootOpenChoice = .cancel
        var confirmCount = 0
        let model = WorkspaceModel(
            recentFoldersStore: store,
            multiRootOpenConfirmer: { _, _ in
                confirmCount += 1
                return nextChoice
            }
        )
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))

        nextChoice = .cancel
        await model.openRecentFolder(at: c.path, presentsError: false)
        XCTAssertEqual(confirmCount, 1)
        XCTAssertEqual(model.roots.map(\.url), [a, b])

        nextChoice = .addToSidebar
        await model.openRecentFolder(at: c.path, presentsError: false)
        XCTAssertEqual(confirmCount, 2)
        XCTAssertEqual(model.roots.map(\.url), [a, b, c])

        nextChoice = .replaceAll
        await model.openRecentFolder(at: d.path, presentsError: false)
        XCTAssertEqual(confirmCount, 3)
        XCTAssertEqual(model.roots.map(\.url), [d])
    }

    private func makeModel(paths: [String]) -> WorkspaceModel {
        WorkspaceModel(recentFoldersStore: makeStore(paths: paths))
    }

    private func makeStore(paths: [String] = []) -> RecentFoldersStore {
        let defaults = makeUserDefaults()
        let store = RecentFoldersStore(userDefaults: defaults)
        store.save(RecentFolderList(paths: paths))
        return store
    }

    private func makeUserDefaults() -> UserDefaults {
        let suiteName = "WorkspaceModelRecentFoldersTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
