import Combine
import Foundation
import XCTest
@testable import Folbi

@MainActor
final class FSEventsTreeRefreshTests: XCTestCase {
    func testFSEventsDirectoryScanningRunsOffMainThreadForDirectoriesSubtreeAndAllRoots() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let expanded = root.appendingPathComponent("Expanded", isDirectory: true)
        let collapsed = root.appendingPathComponent("Collapsed", isDirectory: true)
        try FileManager.default.createDirectory(at: expanded, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: collapsed, withIntermediateDirectories: false)
        try Data("a".utf8).write(to: expanded.appendingPathComponent("initial.txt"))
        try Data("b".utf8).write(to: collapsed.appendingPathComponent("hidden.txt"))

        let recorder = ScanRecorder()
        let model = makeModel(directoryEntryReader: { url in
            recorder.record(url: url, isMainThread: Thread.isMainThread)
            return try FileNode.readEntrySnapshots(of: url, fileManager: .default)
        })
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let rootChildren = try rootNode.loadChildren()
        let expandedNode = try XCTUnwrap(rootChildren.first { $0.name == "Expanded" })
        let collapsedNode = try XCTUnwrap(rootChildren.first { $0.name == "Collapsed" })
        _ = try expandedNode.loadChildren()
        XCTAssertNil(collapsedNode.children)

        let rootFile = root.appendingPathComponent("root_added.txt")
        try Data("root".utf8).write(to: rootFile)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        XCTAssertTrue(rootNode.children?.contains(where: { $0.url == rootFile.standardizedFileURL }) == true)
        XCTAssertTrue(rootNode.children?.contains(where: { $0 === expandedNode }) == true)

        let subFile = expanded.appendingPathComponent("sub_added.txt")
        try Data("sub".utf8).write(to: subFile)
        model.handleFileSystemChange(.directories([root.path: .subtree]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        XCTAssertTrue(expandedNode.children?.contains(where: { $0.url == subFile.standardizedFileURL }) == true)

        let allRootsFile = expanded.appendingPathComponent("all_roots_added.txt")
        try Data("all".utf8).write(to: allRootsFile)
        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        XCTAssertTrue(expandedNode.children?.contains(where: { $0.url == allRootsFile.standardizedFileURL }) == true)

        let entries = recorder.snapshot()
        XCTAssertFalse(entries.isEmpty)
        XCTAssertTrue(entries.allSatisfy { !$0.isMainThread })
        XCTAssertFalse(entries.contains { $0.url == collapsed.standardizedFileURL })
        XCTAssertNil(collapsedNode.children)
    }

    func testOverlappingFSEventsBatchesCoalesceIntoOneActiveAndAtMostOnePendingScan() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirA = root.appendingPathComponent("DirA", isDirectory: true)
        let dirB = root.appendingPathComponent("DirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: false)

        let recorder = ScanRecorder()
        let model = makeModel(
            directoryScanDelay: .milliseconds(80),
            directoryEntryReader: { url in
                recorder.record(url: url, isMainThread: Thread.isMainThread)
                return try FileNode.readEntrySnapshots(of: url, fileManager: .default)
            }
        )
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let children = try rootNode.loadChildren()
        let nodeA = try XCTUnwrap(children.first { $0.name == "DirA" })
        let nodeB = try XCTUnwrap(children.first { $0.name == "DirB" })
        _ = try nodeA.loadChildren()
        _ = try nodeB.loadChildren()

        try Data("1".utf8).write(to: dirA.appendingPathComponent("a1.txt"))
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])

        try Data("2".utf8).write(to: dirA.appendingPathComponent("a2.txt"))
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        try Data("3".utf8).write(to: dirB.appendingPathComponent("b1.txt"))
        model.handleFileSystemChange(.directories([dirB.path: .children]), watchedURLs: [root])
        try Data("4".utf8).write(to: dirA.appendingPathComponent("a3.txt"))
        model.handleFileSystemChange(.directories([dirA.path: .children]), watchedURLs: [root])
        try Data("5".utf8).write(to: dirB.appendingPathComponent("b2.txt"))
        model.handleFileSystemChange(.directories([dirB.path: .children]), watchedURLs: [root])

        await model.waitForTreeRefreshIdle()

        XCTAssertEqual(nodeA.children?.map(\.name), ["a1.txt", "a2.txt", "a3.txt"])
        XCTAssertEqual(nodeB.children?.map(\.name), ["b1.txt", "b2.txt"])

        let entries = recorder.snapshot()
        XCTAssertTrue(entries.allSatisfy { !$0.isMainThread })
        let dirAScans = entries.filter { $0.url == dirA.standardizedFileURL }.count
        let dirBScans = entries.filter { $0.url == dirB.standardizedFileURL }.count
        XCTAssertLessThanOrEqual(dirAScans, 2)
        XCTAssertEqual(dirBScans, 1)
    }

    func testReplaceRootsDiscardsInFlightStaleRefreshSnapshots() async throws {
        let rootA = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let rootB = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try Data("a".utf8).write(to: rootA.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: rootB.appendingPathComponent("b.txt"))

        let model = makeModel(directoryScanDelay: .milliseconds(100))
        let openedA = await model.openRootFolder(rootA, presentsError: false)
        XCTAssertTrue(openedA)
        let nodeA = try XCTUnwrap(model.roots.first)
        _ = try nodeA.loadChildren()

        try Data("new".utf8).write(to: rootA.appendingPathComponent("stale.txt"))
        model.handleFileSystemChange(.allRoots, watchedURLs: [rootA])

        try await Task.sleep(for: .milliseconds(15))
        let openedB = await model.openRootFolder(rootB, presentsError: false)
        XCTAssertTrue(openedB)
        let revisionAfterSwitch = model.treeRevision

        try await Task.sleep(for: .milliseconds(140))
        await model.waitForTreeRefreshIdle()

        XCTAssertEqual(model.roots.map(\.url), [rootB.standardizedFileURL])
        XCTAssertEqual(model.treeRevision, revisionAfterSwitch)
    }

    func testExternalDocumentCheckRunsImmediatelyWithoutWaitingForDirectoryScan() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)

        let model = makeModel(directoryScanDelay: .milliseconds(400))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        _ = try rootNode.loadChildren()
        let openedDoc = await model.openDocument(at: file)
        XCTAssertTrue(openedDoc)

        let reloaded = expectation(description: "文档外部修改不等待目录扫描")
        let observation = model.$text.dropFirst().sink { text in
            if text == "external update" {
                reloaded.fulfill()
            }
        }

        try "external update".write(to: file, atomically: false, encoding: .utf8)
        let clock = ContinuousClock()
        let start = clock.now
        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        await fulfillment(of: [reloaded], timeout: 1)
        let elapsed = start.duration(to: clock.now)

        XCTAssertEqual(model.text, "external update")
        XCTAssertLessThan(elapsed, .milliseconds(250))
        await model.waitForTreeRefreshIdle()
        withExtendedLifetime(observation) {}
    }

    func testOffloadedRefreshPreservesListingInvariants() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let outside = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let model = makeModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        XCTAssertEqual(try rootNode.loadChildren(), [])

        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("FolderB", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Folder2", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("LinkedDir"),
            withDestinationURL: outside
        )
        try Data().write(to: root.appendingPathComponent(".env"))
        try Data().write(to: root.appendingPathComponent("file10.txt"))
        try Data().write(to: root.appendingPathComponent("file2.txt"))

        model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        await model.waitForTreeRefreshIdle()

        let children = try XCTUnwrap(rootNode.children)
        XCTAssertEqual(children.map(\.name), ["Folder2", "FolderB", ".env", "file2.txt", "file10.txt", "LinkedDir"])
        let linkedNode = try XCTUnwrap(children.first { $0.name == "LinkedDir" })
        XCTAssertFalse(linkedNode.isDirectory)
    }

    func testMainThreadBlockingBenchmarkFor5000EntryFixture() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }

        var directories: [URL] = []
        directories.reserveCapacity(50)
        for dirIndex in 0..<50 {
            let dirURL = root.appendingPathComponent(String(format: "dir_%02d", dirIndex), isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false)
            directories.append(dirURL)
            for fileIndex in 0..<100 {
                let fileURL = dirURL.appendingPathComponent(String(format: "file_%03d.txt", fileIndex))
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
        }

        let model = makeModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        let rootNode = try XCTUnwrap(model.roots.first)
        let loadedDirs = try rootNode.loadChildren()
        XCTAssertEqual(loadedDirs.count, 50)
        for dirNode in loadedDirs {
            XCTAssertEqual(try dirNode.loadChildren().count, 100)
        }

        let subtreeAdded = directories[0].appendingPathComponent("z_subtree.txt")
        FileManager.default.createFile(atPath: subtreeAdded.path, contents: nil)
        let revisionBeforeSubtree = model.treeRevision
        let subtreeBlock = measureMainActorBlockingDuration(for: model) {
            model.handleFileSystemChange(.directories([root.path: .subtree]), watchedURLs: [root])
        }
        XCTAssertGreaterThan(model.treeRevision, revisionBeforeSubtree)
        XCTAssertEqual(loadedDirs[0].children?.count, 101)
        XCTAssertLessThan(subtreeBlock.dispatchDuration, .milliseconds(16))
        XCTAssertLessThan(subtreeBlock.maxRunLoopStall, .milliseconds(16))

        let allRootsAdded = directories[49].appendingPathComponent("z_allroots.txt")
        FileManager.default.createFile(atPath: allRootsAdded.path, contents: nil)
        let revisionBeforeAllRoots = model.treeRevision
        let allRootsBlock = measureMainActorBlockingDuration(for: model) {
            model.handleFileSystemChange(.allRoots, watchedURLs: [root])
        }
        XCTAssertGreaterThan(model.treeRevision, revisionBeforeAllRoots)
        XCTAssertEqual(loadedDirs[49].children?.count, 101)
        XCTAssertLessThan(allRootsBlock.dispatchDuration, .milliseconds(16))
        XCTAssertLessThan(allRootsBlock.maxRunLoopStall, .milliseconds(16))
    }

    private func measureMainActorBlockingDuration(
        for model: WorkspaceModel,
        trigger: () -> Void
    ) -> (dispatchDuration: Duration, maxRunLoopStall: Duration) {
        @MainActor
        final class CompletionState {
            var finished = false
        }
        let clock = ContinuousClock()
        let state = CompletionState()

        let dispatchStart = clock.now
        trigger()
        let dispatchDuration = dispatchStart.duration(to: clock.now)

        Task { @MainActor in
            await model.waitForTreeRefreshIdle()
            state.finished = true
        }

        var maxStall = dispatchDuration
        var previousTick = clock.now
        let deadline = clock.now.advanced(by: .seconds(10))
        while !state.finished, clock.now < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
            let now = clock.now
            let tickGap = previousTick.duration(to: now)
            if tickGap > maxStall {
                maxStall = tickGap
            }
            previousTick = now
        }
        XCTAssertTrue(state.finished)
        return (dispatchDuration, maxStall)
    }

    private func makeModel(
        directoryScanDelay: Duration? = nil,
        directoryEntryReader: @escaping @Sendable (URL) throws -> [DirectoryEntrySnapshot] = {
            try FileNode.readEntrySnapshots(of: $0, fileManager: .default)
        }
    ) -> WorkspaceModel {
        let suiteName = "FSEventsTreeRefreshTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            directoryScanDelay: directoryScanDelay,
            directoryEntryReader: directoryEntryReader
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}

private final class ScanRecorder: @unchecked Sendable {
    struct Entry: Sendable {
        let url: URL
        let isMainThread: Bool
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(url: URL, isMainThread: Bool) {
        lock.lock()
        entries.append(Entry(url: url.standardizedFileURL, isMainThread: isMainThread))
        lock.unlock()
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
