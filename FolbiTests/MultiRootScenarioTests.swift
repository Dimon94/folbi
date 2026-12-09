import AppKit
import XCTest
@testable import Folbi

@MainActor
final class MultiRootScenarioTests: XCTestCase {
    func testS1AddsRootWithoutInterruptingEditing() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let document = try fixture.file("a.md", in: a)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        let openedDoc = await model.openFile(at: document)
        XCTAssertTrue(openedDoc)
        model.text = "尚未保存"
        XCTAssertTrue(model.isDirty)

        guard model.addRootFolder(b, presentsError: false) else {
            return XCTFail("S1：有效且不重叠的根文件夹 B 应添加成功")
        }

        XCTAssertEqual(model.roots.map(\.url), [a, b])
        XCTAssertEqual(model.documentURL, document)
        XCTAssertEqual(model.text, "尚未保存")
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.treeSelectionURL, b)
        XCTAssertEqual(model.recentFolders.paths.first, b.path)
    }

    func testS1RestoresBothRootsAfterRelaunch() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        let restored = fixture.makeModel()
        await restored.restoreRootFoldersAtLaunch()
        XCTAssertEqual(restored.roots.map(\.url), [a, b])
    }

    func testS2RejectsOverlapAndSelectsExistingRootOnDuplicate() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let subfolder = try fixture.folder("A/sub")
        let file = try fixture.file("file.txt", in: a)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        let recentBefore = model.recentFolders
        model.treeSelectionURL = subfolder

        XCTAssertFalse(model.addRootFolder(a, presentsError: false))
        XCTAssertEqual(model.treeSelectionURL, a, "S2：重复添加应选中侧边栏中已有的根 A")
        XCTAssertFalse(model.addRootFolder(subfolder, presentsError: false))
        XCTAssertFalse(model.addRootFolder(fixture.directory, presentsError: false))
        XCTAssertFalse(model.addRootFolder(file, presentsError: false))
        XCTAssertEqual(model.treeSelectionURL, a)
        XCTAssertEqual(model.roots.map(\.url), [a])
        XCTAssertEqual(model.recentFolders, recentBefore)
    }

    func testS3OpenReplacesRootSetAndRestoresReplacement() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let c = try fixture.folder("C")
        let document = try fixture.file("a.md", in: a)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false), "S3：应能通过添加入口建立 [A, B]")
        let openedDoc = await model.openFile(at: document)
        XCTAssertTrue(openedDoc)

        let openedC = await model.openRootFolder(c, presentsError: false)
        XCTAssertTrue(openedC)
        XCTAssertEqual(model.roots.map(\.url), [c])
        XCTAssertNil(model.documentURL)
        XCTAssertEqual(model.recentFolders.paths.first, c.path)
        let restored = fixture.makeModel()
        await restored.restoreRootFoldersAtLaunch()
        XCTAssertEqual(restored.roots.map(\.url), [c])
        XCTAssertEqual(fixture.store.loadRootFolderPaths(), [c.path], "S3：替换后应持久化 [C]")
    }

    func testS4RemovesRootsWithoutDeletingFiles() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let document = try fixture.file("a.md", in: a)
        let bFile = try fixture.file("b.txt", in: b)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        model.addRootFolder(b, presentsError: false)
        let openedDoc = await model.openFile(at: document)
        XCTAssertTrue(openedDoc)

        guard await model.removeRootFolder(b) else {
            return XCTFail("S4：应能从侧边栏移除根文件夹 B")
        }
        XCTAssertEqual(model.roots.map(\.url), [a])
        XCTAssertEqual(model.documentURL, document)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bFile.path))

        let removedA = await model.removeRootFolder(a)
        XCTAssertTrue(removedA)
        XCTAssertTrue(model.roots.isEmpty)
        XCTAssertNil(model.documentURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
    }

    func testS6RestorationDropsMissingRootsAndWritesBackSurvivors() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let missing = fixture.directory.appendingPathComponent("X", isDirectory: true)
        fixture.store.saveRootFolderPaths([a.path, missing.path, b.path])
        let model = fixture.makeModel()

        await model.restoreRootFoldersAtLaunch()

        XCTAssertEqual(model.roots.map(\.url), [a, b], "S6：恢复时保留有效根及其顺序")
        XCTAssertEqual(fixture.store.loadRootFolderPaths(), [a.path, b.path])

        fixture.store.saveRootFolderPaths([missing.path])
        let allMissing = fixture.makeModel()
        await allMissing.restoreRootFoldersAtLaunch()

        XCTAssertTrue(allMissing.roots.isEmpty)
        XCTAssertEqual(fixture.store.loadRootFolderPaths(), [], "S6：全部失效时持久化空组")
    }

    func testS7UpgradesRecentFolderToStoredRootSet() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        fixture.store.save(RecentFolderList(paths: [a.path]))
        XCTAssertNil(fixture.store.loadRootFolderPaths())
        let model = fixture.makeModel()

        await model.restoreRootFoldersAtLaunch()

        XCTAssertEqual(model.roots.map(\.url), [a])
        XCTAssertEqual(fixture.store.loadRootFolderPaths(), [a.path], "S7：升级恢复后应持久化 [A]")
    }

    func testS8ResolvesOwningRootAndCopiesItsRelativePath() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let docs = try fixture.folder("B/docs")
        let document = try fixture.file("x.md", in: docs)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        model.addRootFolder(b, presentsError: false)

        guard let owningRoot = model.root(containing: document) else {
            return XCTFail("S8：B/docs/x.md 应能找到所在根 B")
        }
        XCTAssertEqual(owningRoot.url, b)
        model.copyRootRelativePath(document)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "docs/x.md")
    }

    func testS9GitHistoryFollowsTheSelectedRoot() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        try GitTestSupport.runGit(["init", "-q"], in: a)
        let aFile = try fixture.file("a.txt", in: a)
        let bFile = try fixture.file("b.txt", in: b)
        let model = fixture.makeModel()
        model.addRootFolder(a, presentsError: false)
        model.addRootFolder(b, presentsError: false)

        model.treeSelectionURL = aFile
        await model.waitForGitHistoryRefresh()
        XCTAssertEqual(model.gitHistory?.repositoryURL, a, "S9：选中 A 下文件时应显示 A 的 Git 历史")
        model.treeSelectionURL = bFile
        await model.waitForGitHistoryRefresh()
        XCTAssertNil(model.gitHistory)
        model.treeSelectionURL = aFile
        await model.waitForGitHistoryRefresh()
        XCTAssertEqual(model.gitHistory?.repositoryURL, a)
    }

    func testS10FileTreeRefreshesAnExpandedSecondRoot() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline
        coordinator.update(roots: model.roots, revision: model.treeRevision,
                           selectedURL: model.treeSelectionURL, usesBrandSkin: false)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        coordinator.update(roots: model.roots, revision: model.treeRevision,
                           selectedURL: model.treeSelectionURL, usesBrandSkin: false)
        guard coordinator.outlineView(outline, numberOfChildrenOfItem: nil) == 2 else {
            return XCTFail("S10：数据源应显示可展开的第二个根 B")
        }
        let secondRoot = try XCTUnwrap(coordinator.outlineView(outline, child: 1, ofItem: nil) as? FileNode)
        XCTAssertEqual(secondRoot.url, b)
        XCTAssertTrue(outline.isItemExpanded(secondRoot))
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: secondRoot), 0)
        let newFile = try fixture.file("new.txt", in: b)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            let count = coordinator.outlineView(outline, numberOfChildrenOfItem: secondRoot)
            if count == 1 {
                let node = coordinator.outlineView(outline, child: 0, ofItem: secondRoot) as? FileNode
                XCTAssertEqual(node?.url, newFile)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("S10：FSEvents 应让已展开的根 B 列出 new.txt")
    }

    func testFileTreeRefreshesAnExpandedDirectoryReplacedAtTheSamePath() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Root")
        let folder = try fixture.folder("Root/Expanded")
        let replacement = try fixture.folder("Replacement")
        let oldFile = try fixture.file("old.txt", in: folder)
        _ = try fixture.file("new.txt", in: replacement)
        let model = fixture.makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        let expandedNode = try XCTUnwrap(try rootNode.loadChildren().first)
        XCTAssertEqual(try expandedNode.loadChildren().map(\.url), [oldFile])

        try FileManager.default.moveItem(at: folder, to: fixture.directory.appendingPathComponent("Moved"))
        try FileManager.default.moveItem(at: replacement, to: folder)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if rootNode.children?.first?.children?.map(\.name) == ["new.txt"] {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("同名目录被替换后，已展开的子树应显示新文件")
    }

    func testS11OutlineDataSourceListsEveryRoot() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        coordinator.update(roots: model.roots, revision: model.treeRevision,
                           selectedURL: model.treeSelectionURL, usesBrandSkin: false)

        guard coordinator.outlineView(outline, numberOfChildrenOfItem: nil) == 2 else {
            return XCTFail("S11：侧边栏数据源应按顺序提供 A、B 两个顶层项")
        }
        let nodes = try (0..<2).map { try XCTUnwrap(coordinator.outlineView(outline, child: $0, ofItem: nil) as? FileNode) }
        XCTAssertEqual(nodes.map(\.url), [a, b])
    }

    func testS11RootOnlyRemoveMenu() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let child = try fixture.file("b.txt", in: b)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        coordinator.update(roots: model.roots, revision: model.treeRevision,
                           selectedURL: model.treeSelectionURL, usesBrandSkin: false)
        let nodes = try (0..<2).map { try XCTUnwrap(coordinator.outlineView(outline, child: $0, ofItem: nil) as? FileNode) }
        for root in nodes {
            XCTAssertNotNil(coordinator.contextMenu(for: root).item(withTitle: "从侧边栏移除"))
        }
        let childNode = try XCTUnwrap(coordinator.outlineView(outline, child: 0, ofItem: nodes[1]) as? FileNode)
        XCTAssertEqual(childNode.url, child)
        XCTAssertNil(coordinator.contextMenu(for: childNode).item(withTitle: "从侧边栏移除"))
    }

    func testS11ContextMenuAndSelectionGateExcludeRootFoldersFromRenameAndTrash() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let child = try fixture.file("b.txt", in: b)
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        coordinator.update(roots: model.roots, revision: model.treeRevision,
                           selectedURL: model.treeSelectionURL, usesBrandSkin: false)
        let nodes = try (0..<2).map { try XCTUnwrap(coordinator.outlineView(outline, child: $0, ofItem: nil) as? FileNode) }
        for root in nodes {
            let menu = coordinator.contextMenu(for: root)
            XCTAssertNil(menu.item(withTitle: "重命名"))
            XCTAssertNil(menu.item(withTitle: "移到废纸篓"))
            XCTAssertFalse(model.canModifyItem(at: root.url))
        }
        model.treeSelectionURL = a
        XCTAssertFalse(model.canModifySelectedTreeItem)

        let childNode = try XCTUnwrap(coordinator.outlineView(outline, child: 0, ofItem: nodes[1]) as? FileNode)
        let childMenu = coordinator.contextMenu(for: childNode)
        XCTAssertNotNil(childMenu.item(withTitle: "重命名"))
        XCTAssertNotNil(childMenu.item(withTitle: "移到废纸篓"))
        XCTAssertTrue(model.canModifyItem(at: childNode.url))

        model.treeSelectionURL = child
        XCTAssertTrue(model.canModifySelectedTreeItem)
    }

    func testNewItemInDeletedRootReportsMissingFolder() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        try FileManager.default.removeItem(at: b)

        XCTAssertThrowsError(try model.directoryForNewItem(from: b, rootURL: b)) { error in
            XCTAssertEqual(error as? FolbiError, .missingFolder(b))
            XCTAssertTrue(error.localizedDescription.contains("已不存在"))
        }
    }

    func testEmptyAreaContextMenuOffersAddFolderToSidebar() throws {
        let fixture = try makeFixture()
        let model = fixture.makeModel()
        let coordinator = FolderTreeView.Coordinator(model: model)

        let menu = coordinator.emptyAreaContextMenu()
        let item = try XCTUnwrap(menu.item(withTitle: "添加文件夹到侧边栏…"))

        XCTAssertEqual(menu.items.count, 1)
        XCTAssertTrue(item.target === coordinator)
        XCTAssertNotNil(item.action)
    }

    func testInteractiveOpenWithSingleRootSkipsConfirmation() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        var confirmCount = 0
        let model = fixture.makeModel(multiRootOpenConfirmer: { _, _ in
            confirmCount += 1
            return .cancel
        })
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)

        let openedB = await model.openInteractiveFolder(b, presentsError: false)

        XCTAssertTrue(openedB)
        XCTAssertEqual(confirmCount, 0)
        XCTAssertEqual(model.roots.map(\.url), [b])
    }

    func testInteractiveOpenWithMultipleRootsRoutesReplaceAddAndCancel() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let b = try fixture.folder("B")
        let c = try fixture.folder("C")
        let d = try fixture.folder("D")
        let document = try fixture.file("a.md", in: a)
        var nextChoice: MultiRootOpenChoice = .cancel
        var prompts: [(URL, Int)] = []
        let model = fixture.makeModel(multiRootOpenConfirmer: { url, count in
            prompts.append((url, count))
            return nextChoice
        })
        let openedA = await model.openRootFolder(a, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(b, presentsError: false))
        let openedDoc = await model.openFile(at: document)
        XCTAssertTrue(openedDoc)
        model.text = "未保存"
        XCTAssertTrue(model.isDirty)

        nextChoice = .cancel
        let cancelled = await model.openInteractiveFolder(c, presentsError: false)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts[0].0, c)
        XCTAssertEqual(prompts[0].1, 2)
        XCTAssertEqual(model.roots.map(\.url), [a, b])
        XCTAssertEqual(model.documentURL, document)
        XCTAssertEqual(model.text, "未保存")
        XCTAssertTrue(model.isDirty)

        nextChoice = .addToSidebar
        let added = await model.openInteractiveFolder(c, presentsError: false)
        XCTAssertTrue(added)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[1].0, c)
        XCTAssertEqual(prompts[1].1, 2)
        XCTAssertEqual(model.roots.map(\.url), [a, b, c])
        XCTAssertEqual(model.documentURL, document)
        XCTAssertEqual(model.text, "未保存")
        XCTAssertTrue(model.isDirty)

        let saved = await model.save()
        XCTAssertTrue(saved)

        nextChoice = .replaceAll
        let replaced = await model.openInteractiveFolder(d, presentsError: false)
        XCTAssertTrue(replaced)
        XCTAssertEqual(prompts.count, 3)
        XCTAssertEqual(prompts[2].0, d)
        XCTAssertEqual(prompts[2].1, 3)
        XCTAssertEqual(model.roots.map(\.url), [d])
        XCTAssertNil(model.documentURL)
    }

    func testOpenRootFolderPresentsInvalidRootFolderForMissingOrFile() async throws {
        let fixture = try makeFixture()
        let a = try fixture.folder("A")
        let file = try fixture.file("file.txt", in: a)
        let missing = fixture.directory.appendingPathComponent("Missing", isDirectory: true)
        var presented: [(FolbiError?, String)] = []
        let model = fixture.makeModel(errorPresenter: { error, title in
            presented.append((error as? FolbiError, title))
        })

        let openedMissing = await model.openRootFolder(missing, presentsError: true)
        let openedFile = await model.openRootFolder(file, presentsError: true)

        XCTAssertFalse(openedMissing)
        XCTAssertFalse(openedFile)
        XCTAssertEqual(presented.count, 2)
        XCTAssertEqual(presented[0].0, .invalidRootFolder(missing))
        XCTAssertEqual(presented[0].1, "无法打开文件夹")
        XCTAssertEqual(presented[1].0, .invalidRootFolder(file))
        XCTAssertEqual(presented[1].1, "无法打开文件夹")
    }

    private func makeFixture() throws -> Fixture {
        let directory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let suiteName = "MultiRootScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return Fixture(directory: directory, store: RecentFoldersStore(userDefaults: defaults))
    }

    private struct Fixture {
        let directory: URL
        let store: RecentFoldersStore

        @MainActor
        func makeModel(
            errorPresenter: (@MainActor (Error, String) -> Void)? = nil,
            multiRootOpenConfirmer: (@MainActor (URL, Int) -> MultiRootOpenChoice)? = nil
        ) -> WorkspaceModel {
            switch (errorPresenter, multiRootOpenConfirmer) {
            case let (presenter?, confirmer?):
                return WorkspaceModel(
                    recentFoldersStore: store,
                    errorPresenter: presenter,
                    multiRootOpenConfirmer: confirmer
                )
            case let (presenter?, nil):
                return WorkspaceModel(recentFoldersStore: store, errorPresenter: presenter)
            case let (nil, confirmer?):
                return WorkspaceModel(recentFoldersStore: store, multiRootOpenConfirmer: confirmer)
            case (nil, nil):
                return WorkspaceModel(recentFoldersStore: store)
            }
        }

        func folder(_ path: String) throws -> URL {
            let url = directory.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }

        func file(_ name: String, in folder: URL) throws -> URL {
            let url = folder.appendingPathComponent(name, isDirectory: false)
            try Data("初始内容\n".utf8).write(to: url)
            return url
        }
    }
}
