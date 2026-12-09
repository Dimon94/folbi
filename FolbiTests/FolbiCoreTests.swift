import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Folbi

final class FolbiCoreTests: XCTestCase {
    func testDirectoryLoadIncludesDotFilesAndSortsFoldersFirst() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("README.md"))
        try Data().write(to: root.appendingPathComponent(".gitignore"))

        let node = FileNode(url: root, isDirectory: true)
        let children = try node.loadChildren()

        XCTAssertEqual(children.map(\.name), ["Sources", ".gitignore", "README.md"])
    }

    func testDocumentReadRejectsFileLargerThanLimit() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: 17).write(to: file)

        XCTAssertThrowsError(try DocumentIO.readUTF8Text(at: file, maximumBytes: 16)) { error in
            XCTAssertEqual(error as? FolbiError, .fileTooLarge(maximumBytes: 16))
        }
    }

    func testNameValidationRejectsPathTraversal() {
        XCTAssertThrowsError(try DocumentIO.validateNewItemName("../secret"))
        XCTAssertThrowsError(try DocumentIO.validateNewItemName("a/b"))
        XCTAssertNoThrow(try DocumentIO.validateNewItemName("notes.md"))
    }

    func testCreateFileRejectsDanglingSymlinkWithoutCreatingTargetOutsideRoot() throws {
        let workspaceRoot = try makeTemporaryDirectory()
        let outsideDirectory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: workspaceRoot)
            try? FileManager.default.removeItem(at: outsideDirectory)
        }

        let outsideTarget = outsideDirectory.appendingPathComponent("escaped.txt")
        let danglingLink = workspaceRoot.appendingPathComponent("notes.md")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: outsideTarget)

        XCTAssertThrowsError(try WorkspaceModel.createItem(named: "notes.md", in: workspaceRoot, isDirectory: false)) { error in
            XCTAssertEqual(error as? FolbiError, .itemAlreadyExists)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideTarget.path))
    }

    func testCreateDirectoryRejectsDanglingSymlinkWithoutCreatingTargetOutsideRoot() throws {
        let workspaceRoot = try makeTemporaryDirectory()
        let outsideDirectory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: workspaceRoot)
            try? FileManager.default.removeItem(at: outsideDirectory)
        }

        let outsideTarget = outsideDirectory.appendingPathComponent("escaped-dir")
        let danglingLink = workspaceRoot.appendingPathComponent("docs")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: outsideTarget)

        XCTAssertThrowsError(try WorkspaceModel.createItem(named: "docs", in: workspaceRoot, isDirectory: true)) { error in
            XCTAssertEqual(error as? FolbiError, .itemAlreadyExists)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideTarget.path))
    }

    func testCreateItemCreatesRegularFileAndDirectoryInsideParent() throws {
        let workspaceRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }

        let fileURL = try WorkspaceModel.createItem(named: "new.md", in: workspaceRoot, isDirectory: false)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)

        XCTAssertThrowsError(try WorkspaceModel.createItem(named: "new.md", in: workspaceRoot, isDirectory: false)) { error in
            XCTAssertEqual(error as? FolbiError, .itemAlreadyExists)
        }

        let directoryURL = try WorkspaceModel.createItem(named: "subdir", in: workspaceRoot, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    @MainActor
    func testExternalDocumentEditDoesNotReloadAnUnchangedFileTree() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let file = root.appendingPathComponent("notes.md")
        try "# Original\n".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let node = try XCTUnwrap(model.roots.first)
        XCTAssertEqual(try node.loadChildren().map(\.url), [file])
        let openedDoc = await model.openDocument(at: file)
        XCTAssertTrue(openedDoc)
        let treeRevision = model.treeRevision

        let reloaded = expectation(description: "监听器重新载入外部修改")
        let observation = model.$text.dropFirst().sink { text in
            if text == "# External edit\n" { reloaded.fulfill() }
        }
        try "# External edit\n".write(to: file, atomically: false, encoding: .utf8)
        await fulfillment(of: [reloaded], timeout: 2)

        XCTAssertEqual(model.text, "# External edit\n")
        XCTAssertEqual(model.treeRevision, treeRevision, "内容变化无需重新加载文件树")
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testAutomaticSaveKeepsBothEditsWhenDiskChangesBeforeTheWatcherReportsIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "# Original\n".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel()
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let conflict = expectation(description: "自动保存发现外部修改")
        let observation = model.$hasExternalConflict.dropFirst().sink { hasConflict in
            if hasConflict { conflict.fulfill() }
        }
        model.text = "# Local edit\n"
        try "# External edit\n".write(to: file, atomically: true, encoding: .utf8)

        await fulfillment(of: [conflict], timeout: 2)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# External edit\n")
        XCTAssertEqual(model.text, "# Local edit\n")
        XCTAssertTrue(model.isDirty)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testEditorSavesCommittedInputWithoutSavingMarkedText() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        let original = "# 笔记\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 800, height: 600))
        window.orderFront(nil)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findEditor(in: contentView))
        let input = try XCTUnwrap(editor as? NSTextInputClient)
        editor.setAccessibilitySelectedTextRange(NSRange(location: original.utf16.count, length: 0))
        let selection = NSRange(location: NSNotFound, length: 0)

        input.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: selection)
        let unexpectedWrite = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) != original
        }, object: nil)
        unexpectedWrite.isInverted = true
        await fulfillment(of: [unexpectedWrite], timeout: 0.9)

        input.insertText("你", replacementRange: selection)
        let committedWrite = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "# 笔记\n你"
        }, object: nil)
        await fulfillment(of: [committedWrite], timeout: 2)
    }

    @MainActor
    func testRapidDocumentSwitchingCancelsStaleLoad() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "content A".write(to: fileA, atomically: true, encoding: .utf8)
        try "content B".write(to: fileB, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(documentIODelay: .milliseconds(80))

        let firstOpen = Task { await model.openDocument(at: fileA) }
        try await Task.sleep(for: .milliseconds(15))
        let secondOpened = await model.openDocument(at: fileB)
        let firstOpened = await firstOpen.value

        XCTAssertFalse(firstOpened)
        XCTAssertTrue(secondOpened)
        XCTAssertEqual(model.documentURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.text, "content B")
    }

    @MainActor
    func testEditsDuringInFlightWriteRemainDirtyAndTriggerFollowUpAutosave() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(documentIODelay: .milliseconds(100))
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        model.text = "v1"
        let saveTask = Task { await model.save() }
        try await Task.sleep(for: .milliseconds(20))
        model.text = "v2"
        let saved = await saveTask.value

        XCTAssertTrue(saved)
        XCTAssertEqual(model.text, "v2")
        XCTAssertTrue(model.isDirty)

        let flushed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !model.isDirty && (try? String(contentsOf: file, encoding: .utf8)) == "v2"
        }, object: nil)
        await fulfillment(of: [flushed], timeout: 3)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v2")
    }

    @MainActor
    func testExternalConflictDuringAutosavePreservesDiskAndLocalEdits() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(documentIODelay: .milliseconds(80))
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let conflict = expectation(description: "自动保存写入前检测到外部冲突")
        let observation = model.$hasExternalConflict.dropFirst().sink { hasConflict in
            if hasConflict { conflict.fulfill() }
        }
        model.text = "local edit"
        try await Task.sleep(for: .milliseconds(620))
        try "external edit".write(to: file, atomically: true, encoding: .utf8)

        await fulfillment(of: [conflict], timeout: 2)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit")
        XCTAssertEqual(model.text, "local edit")
        XCTAssertTrue(model.isDirty)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testApplicationShouldTerminateFlushesPendingSaveWithTerminateLater() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(documentIODelay: .milliseconds(40))
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let delegate = AppDelegate()
        let cleanReply = delegate.handleTermination(for: model) { _ in
            XCTFail("clean document should terminate immediately")
        }
        XCTAssertEqual(cleanReply, .terminateNow)

        model.text = "pending quit save"
        let terminated = expectation(description: "退出前异步写盘完成")
        @MainActor
        final class TerminationReplyBox {
            var value: Bool?
        }
        let receivedReply = TerminationReplyBox()
        let dirtyReply = delegate.handleTermination(for: model) { shouldTerminate in
            receivedReply.value = shouldTerminate
            terminated.fulfill()
        }
        XCTAssertEqual(dirtyReply, .terminateLater)
        await fulfillment(of: [terminated], timeout: 2)
        XCTAssertEqual(receivedReply.value, true)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "pending quit save")
    }

    @MainActor
    func testMainThreadBlockingBenchmarkFor5MiBDocument() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.Benchmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let payload = String(repeating: "a", count: DocumentIO.maximumDocumentBytes - 16)
        let updatedPayload = String(repeating: "b", count: DocumentIO.maximumDocumentBytes - 16)
        let file = root.appendingPathComponent("large.txt")
        try payload.write(to: file, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let openDispatch = measureMainThreadDispatchWhilePumpingRunLoop {
            let opened = await model.openDocument(at: file)
            XCTAssertTrue(opened)
        }
        XCTAssertEqual(model.text.utf8.count, payload.utf8.count)
        XCTAssertLessThan(openDispatch, .milliseconds(50))

        model.text = updatedPayload
        let saveDispatch = measureMainThreadDispatchWhilePumpingRunLoop {
            let canAbandon = await model.confirmCanAbandonCurrentDocument()
            XCTAssertTrue(canAbandon)
        }
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(try Data(contentsOf: file).count, updatedPayload.utf8.count)
        XCTAssertLessThan(saveDispatch, .milliseconds(50))

        let reloaded = expectation(description: "5 MiB 外部修改异步重载")
        let observation = model.$text.dropFirst().sink { text in
            if text.first == "a" && text.utf8.count == payload.utf8.count {
                reloaded.fulfill()
            }
        }
        try payload.write(to: file, atomically: false, encoding: .utf8)
        await fulfillment(of: [reloaded], timeout: 5)
        XCTAssertEqual(model.text.utf8.count, payload.utf8.count)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testDirectoryScanExecutesOffMainThreadDuringRefreshAndExpansion() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let subdir = root.appendingPathComponent("Subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
        try Data().write(to: subdir.appendingPathComponent("b.txt"))
        try Data().write(to: subdir.appendingPathComponent(".hidden"))

        let suiteName = "FolbiCoreTests.OffMain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = ScanRecorder()
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            onDirectoryScan: { url, isMainThread in
                recorder.record(url: url, isMainThread: isMainThread)
            }
        )
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)

        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: rootNode), 0)
        try await waitUntil { rootNode.children?.count == 1 }

        let subdirNode = try XCTUnwrap(rootNode.children?.first)
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: subdirNode), 0)
        try await waitUntil { subdirNode.children?.map(\.name) == [".hidden", "b.txt"] }

        try Data().write(to: subdir.appendingPathComponent("a.txt"))
        model.handleFileSystemChange(.directories([root.path: .subtree]))
        try await waitUntil { subdirNode.children?.map(\.name) == [".hidden", "a.txt", "b.txt"] }

        let scans = recorder.snapshot
        XCTAssertFalse(scans.isEmpty)
        XCTAssertTrue(scans.allSatisfy { !$0.1 }, "目录扫描必须在非主线程执行")
    }

    @MainActor
    func testRapidFileSystemChangeBurstsCoalesceIntoSingleActiveAndFollowUpScan() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("initial.txt"))

        let suiteName = "FolbiCoreTests.Coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = ScanRecorder()
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            directoryScanDelay: .milliseconds(40),
            onDirectoryScan: { url, isMainThread in
                recorder.record(url: url, isMainThread: isMainThread)
            }
        )
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        _ = try rootNode.loadChildren()

        for index in 0..<6 {
            try Data().write(to: root.appendingPathComponent("file-\(index).txt"))
            model.handleFileSystemChange(.directories([root.path: .children]))
        }
        try await waitUntil(timeout: .seconds(5)) {
            !model.hasActiveTreeRefresh && rootNode.children?.count == 7
        }

        let scans = recorder.snapshot.filter { $0.0 == rootNode.url }
        XCTAssertGreaterThanOrEqual(scans.count, 1)
        XCTAssertLessThanOrEqual(scans.count, 2)
        XCTAssertTrue(scans.allSatisfy { !$0.1 })
    }

    @MainActor
    func testReplaceRootsDiscardsStaleInFlightTreeRefreshSnapshots() async throws {
        let rootA = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let rootB = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try Data().write(to: rootA.appendingPathComponent("a.txt"))
        try Data().write(to: rootB.appendingPathComponent("b.txt"))

        let suiteName = "FolbiCoreTests.StaleRoot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            directoryScanDelay: .milliseconds(80)
        )
        let openedA = await model.openRootFolder(rootA, presentsError: false)
        XCTAssertTrue(openedA)
        let rootANode = try XCTUnwrap(model.roots.first)
        _ = try rootANode.loadChildren()

        try Data().write(to: rootA.appendingPathComponent("stale.txt"))
        model.handleFileSystemChange(.allRoots)
        try await Task.sleep(for: .milliseconds(15))

        let openedB = await model.openRootFolder(rootB, presentsError: false)
        XCTAssertTrue(openedB)
        let revisionAfterSwitch = model.treeRevision

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.roots.map(\.url), [rootB])
        XCTAssertEqual(model.treeRevision, revisionAfterSwitch)
    }

    @MainActor
    func testMainThreadBlockingBenchmarkForTreeRefreshesAndExpansion() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }

        let expandedDirCount = 50
        let filesPerExpandedDir = 100
        let largeUnexpandedFileCount = 2_000

        for dirIndex in 0..<expandedDirCount {
            let dirURL = root.appendingPathComponent(String(format: "dir-%02d", dirIndex), isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false)
            for fileIndex in 0..<filesPerExpandedDir {
                let fileURL = dirURL.appendingPathComponent(String(format: "file-%03d.txt", fileIndex))
                try Data().write(to: fileURL)
            }
        }

        let largeDirURL = root.appendingPathComponent("large-unexpanded", isDirectory: true)
        try FileManager.default.createDirectory(at: largeDirURL, withIntermediateDirectories: false)
        for fileIndex in 0..<largeUnexpandedFileCount {
            let fileURL = largeDirURL.appendingPathComponent(String(format: "entry-%04d.txt", fileIndex))
            try Data().write(to: fileURL)
        }

        let suiteName = "FolbiCoreTests.TreeBenchmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        let topLevelDirs = try rootNode.loadChildren()
        for child in topLevelDirs where child.name.hasPrefix("dir-") {
            _ = try child.loadChildren()
        }
        let largeDirNode = try XCTUnwrap(topLevelDirs.first(where: { $0.name == "large-unexpanded" }))
        XCTAssertNil(largeDirNode.children)

        let lastExpandedDirURL = root.appendingPathComponent("dir-49", isDirectory: true)
        try Data().write(to: lastExpandedDirURL.appendingPathComponent("added-subtree.txt"))
        let revisionBeforeSubtree = model.treeRevision
        let subtreeBlock = measureMaxMainThreadBlock(
            trigger: {
                model.handleFileSystemChange(.directories([root.path: .subtree]))
            },
            isComplete: {
                !model.hasActiveTreeRefresh && model.treeRevision > revisionBeforeSubtree
            }
        )
        XCTAssertLessThan(subtreeBlock, .milliseconds(16))

        let firstExpandedDirURL = root.appendingPathComponent("dir-00", isDirectory: true)
        try Data().write(to: firstExpandedDirURL.appendingPathComponent("added-allroots.txt"))
        let revisionBeforeAllRoots = model.treeRevision
        let allRootsBlock = measureMaxMainThreadBlock(
            trigger: {
                model.handleFileSystemChange(.allRoots)
            },
            isComplete: {
                !model.hasActiveTreeRefresh && model.treeRevision > revisionBeforeAllRoots
            }
        )
        XCTAssertLessThan(allRootsBlock, .milliseconds(16))

        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        var initialReturnedCount = -1
        let expansionBlock = measureMaxMainThreadBlock(
            trigger: {
                initialReturnedCount = coordinator.outlineView(outline, numberOfChildrenOfItem: largeDirNode)
            },
            isComplete: {
                largeDirNode.children?.count == largeUnexpandedFileCount
            }
        )
        XCTAssertEqual(initialReturnedCount, 0)
        XCTAssertLessThan(expansionBlock, .milliseconds(16))
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: largeDirNode), largeUnexpandedFileCount)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition())
    }

    @MainActor
    private func measureMaxMainThreadBlock(
        timeout: Duration = .seconds(10),
        trigger: () -> Void,
        isComplete: () -> Bool
    ) -> Duration {
        let clock = ContinuousClock()
        let triggerStart = clock.now
        trigger()
        var maxBlock = triggerStart.duration(to: clock.now)
        let deadline = clock.now.advanced(by: timeout)
        while !isComplete(), clock.now < deadline {
            let tickStart = clock.now
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
            let tickElapsed = tickStart.duration(to: clock.now)
            if tickElapsed > maxBlock {
                maxBlock = tickElapsed
            }
        }
        XCTAssertTrue(isComplete())
        return maxBlock
    }

    private final class ScanRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(URL, Bool)] = []

        func record(url: URL, isMainThread: Bool) {
            lock.lock()
            entries.append((url, isMainThread))
            lock.unlock()
        }

        var snapshot: [(URL, Bool)] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    @MainActor
    private func measureMainThreadDispatchWhilePumpingRunLoop(
        operation: @escaping @MainActor () async -> Void
    ) -> Duration {
        @MainActor
        final class CompletionState {
            var finished = false
        }
        let clock = ContinuousClock()
        let state = CompletionState()
        let start = clock.now
        Task { @MainActor in
            await operation()
            state.finished = true
        }
        let dispatchDuration = start.duration(to: clock.now)
        let deadline = clock.now.advanced(by: .seconds(5))
        while !state.finished, clock.now < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        XCTAssertTrue(state.finished)
        return dispatchDuration
    }

    @MainActor
    private func findEditor(in view: NSView) -> NSView? {
        if view is NSTextInputClient, view.accessibilityRole() == .textArea { return view }
        for subview in view.subviews {
            if let editor = findEditor(in: subview) { return editor }
        }
        return nil
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
