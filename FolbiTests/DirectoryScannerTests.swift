import AppKit
import XCTest
@testable import Folbi

@MainActor
final class DirectoryScannerTests: XCTestCase {
    func testDirectoryScannerPreservesListingInvariants() async throws {
        let root = try makeTemporaryDirectory()
        let externalDir = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: externalDir)
        }

        try FileManager.default.createDirectory(at: root.appendingPathComponent("dir10"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dir2"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".hiddenDir"), withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("file10.txt"))
        try Data().write(to: root.appendingPathComponent("file2.txt"))
        try Data().write(to: root.appendingPathComponent(".gitignore"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("linkedDir"),
            withDestinationURL: externalDir
        )

        let scanner = DirectoryScannerActor()
        let entries = try await scanner.readChildren(of: root)

        XCTAssertEqual(
            entries.map(\.name),
            [".hiddenDir", "dir2", "dir10", ".gitignore", "file2.txt", "file10.txt", "linkedDir"]
        )
        let linked = try XCTUnwrap(entries.first(where: { $0.name == "linkedDir" }))
        XCTAssertFalse(linked.isDirectory)
    }

    func testDirectoryScanningRunsOffMainThread() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data("a".utf8).write(to: sub.appendingPathComponent("a.txt"))

        let recorder = MainThreadRecorder()
        let model = try makeModel(directoryScanObserver: { isMain in
            recorder.record(isMain)
        })

        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let subNode = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "Sub" }))

        model.loadChildrenIfNeeded(for: subNode, presentsError: false)
        await model.waitForTreeWork()
        XCTAssertEqual(subNode.children?.map(\.name), ["a.txt"])

        try Data("b".utf8).write(to: sub.appendingPathComponent("b.txt"))
        model.handleFileSystemChange(.directories([sub.path: .children]), watchedURLs: [root])
        await model.waitForTreeWork()
        XCTAssertEqual(subNode.children?.map(\.name), ["a.txt", "b.txt"])

        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        await model.waitForTreeWork()

        let observed = recorder.recordedValues
        XCTAssertGreaterThanOrEqual(observed.count, 4)
        XCTAssertTrue(observed.allSatisfy { !$0 })
    }

    func testSingleDirectoryRefreshUsesTargetedReloadItemInsteadOfReloadData() async throws {
        let root = try makeTemporaryDirectory()
        let secondRoot = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        let dirA = root.appendingPathComponent("DirA", isDirectory: true)
        let dirB = root.appendingPathComponent("DirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: false)
        let fileA = dirA.appendingPathComponent("a.txt")
        try Data("initial".utf8).write(to: fileA)

        let model = try makeModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let dirANode = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "DirA" }))
        let dirBNode = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "DirB" }))
        _ = try dirANode.loadChildren()
        _ = try dirBNode.loadChildren()

        let (coordinator, outline) = makeOutline(model: model)
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        outline.expandItem(dirANode)
        outline.expandItem(dirBNode)
        outline.resetCounters()

        let revisionBeforeContentEdit = model.treeRevision
        try Data("edited".utf8).write(to: fileA)
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        await model.waitForTreeWork()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        XCTAssertEqual(model.treeRevision, revisionBeforeContentEdit)
        XCTAssertEqual(outline.reloadDataCount, 0)
        XCTAssertTrue(outline.reloadedItems.isEmpty)

        try Data("new".utf8).write(to: dirA.appendingPathComponent("added.txt"))
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        await model.waitForTreeWork()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        XCTAssertEqual(outline.reloadDataCount, 0)
        XCTAssertEqual(outline.reloadedItems.count, 1)
        XCTAssertTrue(outline.reloadedItems.first === dirANode)
        XCTAssertEqual(outline.reloadedChildrenFlags, [true])
        XCTAssertEqual(dirANode.children?.map(\.name), ["a.txt", "added.txt"])

        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: true
        )
        XCTAssertEqual(outline.reloadDataCount, 1)

        XCTAssertTrue(model.addRootFolder(secondRoot, presentsError: false))
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: true
        )
        XCTAssertEqual(outline.reloadDataCount, 2)
    }

    func testRapidRootReplacementDuringActiveScanCancelsStaleDiffsWithoutDesync() async throws {
        let rootA = try makeTemporaryDirectory()
        let rootB = try makeTemporaryDirectory()
        let rootC = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
            try? FileManager.default.removeItem(at: rootC)
        }
        try Data("a".utf8).write(to: rootA.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: rootB.appendingPathComponent("b.txt"))
        try Data("c".utf8).write(to: rootC.appendingPathComponent("c.txt"))

        let model = try makeModel(directoryScannerDelay: .milliseconds(60))
        let openedA = await model.openRootFolder(rootA, presentsError: false)
        XCTAssertTrue(openedA)
        let (coordinator, outline) = makeOutline(model: model)
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        try Data("a2".utf8).write(to: rootA.appendingPathComponent("a2.txt"))
        model.handleFileSystemChange(.allRoots, watchedURLs: [rootA])

        let openedB = await model.openRootFolder(rootB, presentsError: false)
        XCTAssertTrue(openedB)
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        model.handleFileSystemChange(.allRoots, watchedURLs: [rootB])

        let removedB = await model.removeRootFolder(rootB)
        XCTAssertTrue(removedB)
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        let openedC = await model.openRootFolder(rootC, presentsError: false)
        XCTAssertTrue(openedC)
        outline.resetCounters()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        await model.waitForTreeWork()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        XCTAssertEqual(model.roots.map(\.url), [rootC])
        for reloadedNode in outline.reloadedItems {
            XCTAssertTrue(model.isNodeAttached(reloadedNode))
        }
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: nil), 1)
        let displayedRoot = try XCTUnwrap(coordinator.outlineView(outline, child: 0, ofItem: nil) as? FileNode)
        XCTAssertEqual(displayedRoot.url, rootC)
        XCTAssertEqual(displayedRoot.children?.map(\.name), ["c.txt"])
    }

    func testCoalescingOverlappingDirectoryChangesAndAllRootsSuperseding() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirA = root.appendingPathComponent("A", isDirectory: true)
        let dirB = root.appendingPathComponent("B", isDirectory: true)
        let dirC = root.appendingPathComponent("C", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: false)

        let model = try makeModel(directoryScannerDelay: .milliseconds(40))
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let nodeA = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "A" }))
        let nodeB = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "B" }))
        let nodeC = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "C" }))
        _ = try nodeA.loadChildren()
        _ = try nodeB.loadChildren()
        _ = try nodeC.loadChildren()

        try Data("1".utf8).write(to: dirA.appendingPathComponent("1.txt"))
        try Data("2".utf8).write(to: dirB.appendingPathComponent("2.txt"))
        try Data("3".utf8).write(to: dirC.appendingPathComponent("3.txt"))

        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        model.handleFileSystemChange(.directories([dirB.path: .children]), watchedURLs: [root])
        model.handleFileSystemChange(.directories([dirC.path: .children]), watchedURLs: [root])
        await model.waitForTreeWork()

        XCTAssertEqual(nodeA.children?.map(\.name), ["1.txt"])
        XCTAssertEqual(nodeB.children?.map(\.name), ["2.txt"])
        XCTAssertEqual(nodeC.children?.map(\.name), ["3.txt"])

        try Data("4".utf8).write(to: dirA.appendingPathComponent("4.txt"))
        try Data("5".utf8).write(to: dirC.appendingPathComponent("5.txt"))
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        await model.waitForTreeWork()

        XCTAssertEqual(nodeA.children?.map(\.name), ["1.txt", "4.txt"])
        XCTAssertEqual(nodeC.children?.map(\.name), ["3.txt", "5.txt"])
    }

    func testLargeWorkspaceRefreshBenchmark5000EntriesAndTargetedReload() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        var expandedDirs: [URL] = []
        for dirIndex in 0..<50 {
            let dirURL = root.appendingPathComponent(String(format: "dir-%02d", dirIndex), isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false)
            expandedDirs.append(dirURL)
            for fileIndex in 0..<100 {
                let fileURL = dirURL.appendingPathComponent(String(format: "file-%03d.txt", fileIndex))
                try Data().write(to: fileURL)
            }
        }

        let unexpandedDir = root.appendingPathComponent("unexpanded-2000", isDirectory: true)
        try FileManager.default.createDirectory(at: unexpandedDir, withIntermediateDirectories: false)
        for fileIndex in 0..<2000 {
            let fileURL = unexpandedDir.appendingPathComponent(String(format: "bulk-%04d.txt", fileIndex))
            try Data().write(to: fileURL)
        }

        let model = try makeModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let expandedNodes = try XCTUnwrap(rootNode.children).filter { $0.name.hasPrefix("dir-") }
        XCTAssertEqual(expandedNodes.count, 50)
        for node in expandedNodes {
            _ = try node.loadChildren()
        }
        let unexpandedNode = try XCTUnwrap(rootNode.children?.first(where: { $0.name == "unexpanded-2000" }))
        XCTAssertNil(unexpandedNode.children)

        let (coordinator, outline) = makeOutline(model: model)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 280, height: 600))
        scrollView.documentView = outline
        defer { scrollView.documentView = nil }
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        for node in expandedNodes {
            outline.expandItem(node)
        }
        outline.resetCounters()

        let targetDirURL = expandedDirs[25]
        let targetNode = try XCTUnwrap(expandedNodes.first(where: { $0.url == targetDirURL.standardizedFileURL }))
        try Data("new".utf8).write(to: targetDirURL.appendingPathComponent("added.txt"))

        let clock = ContinuousClock()
        let subtreeDispatchStart = clock.now
        model.handleFileSystemChange(.directories([targetDirURL.path: .subtree]), watchedURLs: [root])
        let subtreeMainThreadBlocking = subtreeDispatchStart.duration(to: clock.now)
        await model.waitForTreeWork()

        let targetedReloadStart = clock.now
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        let targetedReloadDuration = targetedReloadStart.duration(to: clock.now)

        XCTAssertLessThan(subtreeMainThreadBlocking, .milliseconds(8))
        XCTAssertEqual(outline.reloadDataCount, 0)
        XCTAssertEqual(outline.reloadedItems.count, 1)
        XCTAssertTrue(outline.reloadedItems.first === targetNode)
        XCTAssertEqual(targetNode.children?.count, 101)
        XCTAssertNil(unexpandedNode.children)

        let allRootsDispatchStart = clock.now
        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        let allRootsMainThreadBlocking = allRootsDispatchStart.duration(to: clock.now)
        await model.waitForTreeWork()

        XCTAssertLessThan(allRootsMainThreadBlocking, .milliseconds(8))
        XCTAssertGreaterThanOrEqual(targetedReloadDuration, .zero)
        XCTAssertNil(unexpandedNode.children)
    }

    private func makeModel(
        directoryScannerDelay: Duration? = nil,
        directoryScanObserver: (@Sendable (Bool) -> Void)? = nil
    ) throws -> WorkspaceModel {
        let suiteName = "DirectoryScannerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            directoryScannerDelay: directoryScannerDelay,
            directoryScanObserver: directoryScanObserver
        )
    }

    private func makeOutline(model: WorkspaceModel) -> (FolderTreeView.Coordinator, SpyOutlineView) {
        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = SpyOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline
        return (coordinator, outline)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url.resolvingSymlinksInPath()
    }
}

private final class SpyOutlineView: NSOutlineView {
    var reloadDataCount = 0
    var reloadedItems: [FileNode] = []
    var reloadedChildrenFlags: [Bool] = []

    func resetCounters() {
        reloadDataCount = 0
        reloadedItems.removeAll()
        reloadedChildrenFlags.removeAll()
    }

    override func reloadData() {
        reloadDataCount += 1
        super.reloadData()
    }

    override func reloadItem(_ item: Any?, reloadChildren: Bool) {
        if let node = item as? FileNode {
            reloadedItems.append(node)
            reloadedChildrenFlags.append(reloadChildren)
        }
        super.reloadItem(item, reloadChildren: reloadChildren)
    }
}

private final class MainThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func record(_ isMainThread: Bool) {
        lock.lock()
        values.append(isMainThread)
        lock.unlock()
    }

    var recordedValues: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
