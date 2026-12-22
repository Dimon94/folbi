import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Folbi

final class FolbiCoreTests: XCTestCase {
    func testDirectoryLoadIncludesDotFilesAndSortsFoldersFirst() throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("README.md"))
        try Data().write(to: root.appendingPathComponent(".gitignore"))

        let node = FileNode(url: root, isDirectory: true)
        let children = try node.loadChildren()

        XCTAssertEqual(children.map(\.name), ["Sources", ".gitignore", "README.md"])
    }

    func testDocumentReadRejectsFileLargerThanLimit() throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let workspaceRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        let outsideDirectory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let workspaceRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        let outsideDirectory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let workspaceRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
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
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "# Original\n".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel()
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let conflict = expectation(description: "自动保存发现外部修改")
        let observation = model.$externalDocumentState.dropFirst().sink { state in
            if state == .modifiedOnDisk { conflict.fulfill() }
        }
        model.text = "# Local edit\n"
        try "# External edit\n".write(to: file, atomically: true, encoding: .utf8)

        await fulfillment(of: [conflict], timeout: 2)
        XCTAssertEqual(model.externalDocumentState, .modifiedOnDisk)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# External edit\n")
        XCTAssertEqual(model.text, "# Local edit\n")
        XCTAssertTrue(model.isDirty)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testEditorSavesCommittedInputWithoutSavingMarkedText() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel(documentIODelay: .milliseconds(80))
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        let conflict = expectation(description: "自动保存写入前检测到外部冲突")
        let observation = model.$externalDocumentState.dropFirst().sink { state in
            if state == .modifiedOnDisk { conflict.fulfill() }
        }
        model.text = "local edit"
        try await Task.sleep(for: .milliseconds(620))
        try "external edit".write(to: file, atomically: true, encoding: .utf8)

        await fulfillment(of: [conflict], timeout: 2)
        XCTAssertEqual(model.externalDocumentState, .modifiedOnDisk)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit")
        XCTAssertEqual(model.text, "local edit")
        XCTAssertTrue(model.isDirty)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testApplicationShouldTerminateFlushesPendingSaveWithTerminateLater() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
    func testCleanFileDeletionSetsDeletedStateAllowsRecreateAndClose() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.CleanDelete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let file = root.appendingPathComponent("notes.md")
        try "# Saved\n".write(to: file, atomically: true, encoding: .utf8)

        var conflictPromptStates: [ExternalDocumentState] = []
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            externalConflictPrompt: { state in
                conflictPromptStates.append(state)
                return .overwrite
            }
        )
        XCTAssertFalse(model.canSave)
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: file)
        XCTAssertTrue(openedDoc)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)
        XCTAssertFalse(model.canSave)

        let firstDeletion = expectation(description: "干净文件被删除后进入已删除状态")
        let firstObservation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            firstDeletion.fulfill()
        }
        try FileManager.default.removeItem(at: file)
        await fulfillment(of: [firstDeletion], timeout: 2)
        withExtendedLifetime(firstObservation) {}

        XCTAssertEqual(model.externalDocumentState, .deletedOrMoved)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)
        XCTAssertTrue(model.canSave)
        XCTAssertEqual(model.text, "# Saved\n")

        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(conflictPromptStates, [.deletedOrMoved])
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# Saved\n")

        let secondDeletion = expectation(description: "再次删除文件触发已删除状态")
        let secondObservation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            secondDeletion.fulfill()
        }
        try FileManager.default.removeItem(at: file)
        await fulfillment(of: [secondDeletion], timeout: 2)
        withExtendedLifetime(secondObservation) {}

        let overwritten = await model.overwriteDiskFromBuffer(presentsError: false)
        XCTAssertTrue(overwritten)
        XCTAssertEqual(conflictPromptStates.count, 1)
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# Saved\n")

        let thirdDeletion = expectation(description: "第三次删除文件后允许直接关闭")
        let thirdObservation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            thirdDeletion.fulfill()
        }
        try FileManager.default.removeItem(at: file)
        await fulfillment(of: [thirdDeletion], timeout: 2)
        withExtendedLifetime(thirdObservation) {}

        model.closeCurrentDocument()
        XCTAssertNil(model.documentURL)
        XCTAssertEqual(model.text, "")
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)
    }

    @MainActor
    func testCleanDeletedOrUnreadableFileAllowsNavigationAndQuitWithoutPrompt() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let otherRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let suiteName = "FolbiCoreTests.CleanAbandon.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "buffer A".write(to: fileA, atomically: true, encoding: .utf8)
        try "buffer B".write(to: fileB, atomically: true, encoding: .utf8)

        final class AbandonCounter {
            var count = 0
        }
        let abandonCounter = AbandonCounter()
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            abandonDocumentPrompt: { _, _ in
                abandonCounter.count += 1
                return .cancel
            }
        )
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: fileA)
        XCTAssertTrue(openedDoc)

        let deleted = expectation(description: "外部删除干净文档进入已删除状态")
        let observation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            deleted.fulfill()
        }
        try FileManager.default.removeItem(at: fileA)
        await fulfillment(of: [deleted], timeout: 2)
        withExtendedLifetime(observation) {}

        XCTAssertEqual(model.externalDocumentState, .deletedOrMoved)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)
        XCTAssertEqual(model.text, "buffer A")

        let delegate = AppDelegate()
        let terminateReply = delegate.handleTermination(for: model) { _ in
            XCTFail("clean deleted document should terminate immediately")
        }
        XCTAssertEqual(terminateReply, .terminateNow)
        XCTAssertEqual(abandonCounter.count, 0)

        let switchedDocument = await model.openDocument(at: fileB)
        XCTAssertTrue(switchedDocument)
        XCTAssertEqual(abandonCounter.count, 0)
        XCTAssertEqual(model.documentURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.text, "buffer B")

        let unreadable = expectation(description: "外部写入非法 UTF-8 进入不可读状态")
        let unreadableObservation = model.$externalDocumentState.dropFirst().filter {
            if case .unreadableOnDisk = $0 { return true }
            return false
        }.prefix(1).sink { _ in
            unreadable.fulfill()
        }
        try Data([0xFF, 0xFE, 0x80]).write(to: fileB, options: .atomic)
        await fulfillment(of: [unreadable], timeout: 2)
        withExtendedLifetime(unreadableObservation) {}

        XCTAssertEqual(model.externalDocumentState, .unreadableOnDisk(reason: FolbiError.notUTF8.localizedDescription))
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)

        let unreadableTerminateReply = delegate.handleTermination(for: model) { _ in
            XCTFail("clean unreadable document should terminate immediately")
        }
        XCTAssertEqual(unreadableTerminateReply, .terminateNow)

        let switchedRoot = await model.openRootFolder(otherRoot, presentsError: false)
        XCTAssertTrue(switchedRoot)
        XCTAssertEqual(abandonCounter.count, 0)

        let reopenedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(reopenedRoot)
        try "buffer A2".write(to: fileA, atomically: true, encoding: .utf8)
        let reopenedDoc = await model.openDocument(at: fileA)
        XCTAssertTrue(reopenedDoc)

        let deletedBeforeRemove = expectation(description: "移除根前删除干净文档")
        let removeObservation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            deletedBeforeRemove.fulfill()
        }
        try FileManager.default.removeItem(at: fileA)
        await fulfillment(of: [deletedBeforeRemove], timeout: 2)
        withExtendedLifetime(removeObservation) {}

        let removedRoot = await model.removeRootFolder(root)
        XCTAssertTrue(removedRoot)
        XCTAssertEqual(abandonCounter.count, 0)
        XCTAssertNil(model.documentURL)
    }

    @MainActor
    func testDirectReloadResolvesConflictAndClassifiesUnreadableDiskFiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.DirectReload.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: file)
        XCTAssertTrue(openedDoc)

        let conflict = expectation(description: "外部修改触发脏缓冲区冲突")
        let observation = model.$externalDocumentState.dropFirst().filter { $0 == .modifiedOnDisk }.prefix(1).sink { _ in
            conflict.fulfill()
        }
        model.text = "local edit"
        try "external edit".write(to: file, atomically: true, encoding: .utf8)
        await fulfillment(of: [conflict], timeout: 2)
        withExtendedLifetime(observation) {}

        XCTAssertEqual(model.externalDocumentState, .modifiedOnDisk)
        XCTAssertTrue(model.isDirty)
        XCTAssertTrue(model.canSave)

        let reloaded = await model.reloadFromDisk(presentsError: false)
        XCTAssertTrue(reloaded)
        XCTAssertEqual(model.text, "external edit")
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertFalse(model.canSave)

        let brokenConflict = expectation(description: "写入非法 UTF-8 进入不可读状态")
        let brokenObservation = model.$externalDocumentState.dropFirst().filter {
            if case .unreadableOnDisk = $0 { return true }
            return false
        }.prefix(1).sink { _ in
            brokenConflict.fulfill()
        }
        try Data([0xFF, 0xFE, 0x80]).write(to: file, options: .atomic)
        await fulfillment(of: [brokenConflict], timeout: 2)
        withExtendedLifetime(brokenObservation) {}

        XCTAssertEqual(model.externalDocumentState, .unreadableOnDisk(reason: FolbiError.notUTF8.localizedDescription))
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.hasUnresolvedDocumentChanges)
        XCTAssertTrue(model.canSave)
        XCTAssertEqual(model.text, "external edit")

        let overwritten = await model.overwriteDiskFromBuffer(presentsError: false)
        XCTAssertTrue(overwritten)
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit")

        let oversizedConflict = expectation(description: "写入超过 5 MiB 进入不可读状态")
        let oversizedObservation = model.$externalDocumentState.dropFirst().filter {
            if case .unreadableOnDisk = $0 { return true }
            return false
        }.prefix(1).sink { _ in
            oversizedConflict.fulfill()
        }
        let oversizedData = Data(repeating: 0x61, count: DocumentIO.maximumDocumentBytes + 16)
        try oversizedData.write(to: file, options: .atomic)
        await fulfillment(of: [oversizedConflict], timeout: 5)
        withExtendedLifetime(oversizedObservation) {}

        XCTAssertEqual(
            model.externalDocumentState,
            .unreadableOnDisk(reason: FolbiError.fileTooLarge(maximumBytes: DocumentIO.maximumDocumentBytes).localizedDescription)
        )
        XCTAssertFalse(model.isDirty)
        model.closeCurrentDocument()
        XCTAssertNil(model.documentURL)
        XCTAssertEqual(model.externalDocumentState, .synced)
    }

    @MainActor
    func testDirtyDeletedFileShowsSingleUnifiedPromptWithoutChainingConflictAlert() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.DirtyDeleted.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "initial A".write(to: fileA, atomically: true, encoding: .utf8)
        try "initial B".write(to: fileB, atomically: true, encoding: .utf8)

        final class PromptState {
            var abandonPrompts: [(String, ExternalDocumentState)] = []
            var nextDecision: AbandonDocumentDecision = .save
            var conflictPromptCount = 0
        }
        let promptState = PromptState()
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            abandonDocumentPrompt: { name, state in
                promptState.abandonPrompts.append((name, state))
                return promptState.nextDecision
            },
            externalConflictPrompt: { _ in
                promptState.conflictPromptCount += 1
                return .cancel
            }
        )
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedA = await model.openDocument(at: fileA)
        XCTAssertTrue(openedA)

        model.text = "unsaved A"
        let deleted = expectation(description: "脏文件被外部删除")
        let observation = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            deleted.fulfill()
        }
        try FileManager.default.removeItem(at: fileA)
        await fulfillment(of: [deleted], timeout: 2)
        withExtendedLifetime(observation) {}

        XCTAssertEqual(model.externalDocumentState, .deletedOrMoved)
        XCTAssertTrue(model.isDirty)
        XCTAssertTrue(model.hasUnresolvedDocumentChanges)

        promptState.nextDecision = .save
        let closedAfterRecreate = await model.closeActiveTab()
        XCTAssertTrue(closedAfterRecreate)
        XCTAssertEqual(promptState.abandonPrompts.count, 1)
        XCTAssertEqual(promptState.abandonPrompts.first?.0, "a.md")
        XCTAssertEqual(promptState.abandonPrompts.first?.1, .deletedOrMoved)
        XCTAssertEqual(promptState.conflictPromptCount, 0)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "unsaved A")
        XCTAssertNil(model.documentURL)

        let openedB = await model.openDocument(at: fileB)
        XCTAssertTrue(openedB)
        model.text = "unsaved B"
        let deletedB = expectation(description: "第二个脏文件被外部删除")
        let observationB = model.$externalDocumentState.dropFirst().filter { $0 == .deletedOrMoved }.prefix(1).sink { _ in
            deletedB.fulfill()
        }
        try FileManager.default.removeItem(at: fileB)
        await fulfillment(of: [deletedB], timeout: 2)
        withExtendedLifetime(observationB) {}

        promptState.nextDecision = .discard
        let closedAfterDiscard = await model.closeActiveTab()
        XCTAssertTrue(closedAfterDiscard)
        XCTAssertEqual(promptState.abandonPrompts.count, 2)
        XCTAssertEqual(promptState.abandonPrompts.last?.1, .deletedOrMoved)
        XCTAssertEqual(promptState.conflictPromptCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertNil(model.documentURL)
    }

    @MainActor
    func testDirtyModifiedFileResolvesInSingleStepWithoutChainingConflictAlert() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.DirtyModified.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileA = root.appendingPathComponent("a.md")
        try "initial A".write(to: fileA, atomically: true, encoding: .utf8)

        final class PromptState {
            var abandonPrompts: [(String, ExternalDocumentState)] = []
            var nextDecision: AbandonDocumentDecision = .reload
            var conflictPromptCount = 0
        }
        let promptState = PromptState()
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            abandonDocumentPrompt: { name, state in
                promptState.abandonPrompts.append((name, state))
                return promptState.nextDecision
            },
            externalConflictPrompt: { _ in
                promptState.conflictPromptCount += 1
                return .cancel
            }
        )
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedA = await model.openDocument(at: fileA)
        XCTAssertTrue(openedA)

        model.text = "local A"
        let modified = expectation(description: "脏文件被外部修改")
        let observation = model.$externalDocumentState.dropFirst().filter { $0 == .modifiedOnDisk }.prefix(1).sink { _ in
            modified.fulfill()
        }
        try "external A".write(to: fileA, atomically: true, encoding: .utf8)
        await fulfillment(of: [modified], timeout: 2)
        withExtendedLifetime(observation) {}

        promptState.nextDecision = .reload
        let closedAfterReload = await model.closeActiveTab()
        XCTAssertFalse(closedAfterReload)
        XCTAssertEqual(promptState.abandonPrompts.count, 1)
        XCTAssertEqual(promptState.abandonPrompts.first?.1, .modifiedOnDisk)
        XCTAssertEqual(promptState.conflictPromptCount, 0)
        XCTAssertEqual(model.documentURL, fileA.standardizedFileURL)
        XCTAssertEqual(model.text, "external A")
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)

        model.text = "local A overwrite"
        let modifiedAgain = expectation(description: "脏文件再次被外部修改")
        let secondObservation = model.$externalDocumentState.dropFirst().filter { $0 == .modifiedOnDisk }.prefix(1).sink { _ in
            modifiedAgain.fulfill()
        }
        try "external A 2".write(to: fileA, atomically: true, encoding: .utf8)
        await fulfillment(of: [modifiedAgain], timeout: 2)
        withExtendedLifetime(secondObservation) {}

        promptState.nextDecision = .save
        let closedAfterOverwrite = await model.closeActiveTab()
        XCTAssertTrue(closedAfterOverwrite)
        XCTAssertEqual(promptState.abandonPrompts.count, 2)
        XCTAssertEqual(promptState.abandonPrompts.last?.1, .modifiedOnDisk)
        XCTAssertEqual(promptState.conflictPromptCount, 0)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "local A overwrite")
        XCTAssertNil(model.documentURL)
    }

    @MainActor
    func testMainThreadBlockingBenchmarkFor5MiBDocument() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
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

    func testRenameSelectionRangeSelectsStemForFilesAndFullNameForDirectoriesAndDotfiles() {
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "INDEX.md", isDirectory: false),
            NSRange(location: 0, length: 5)
        )
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "archive.tar.gz", isDirectory: false),
            NSRange(location: 0, length: 11)
        )
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: ".gitignore", isDirectory: false),
            NSRange(location: 0, length: 10)
        )
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "Makefile", isDirectory: false),
            NSRange(location: 0, length: 8)
        )
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "v1.0", isDirectory: true),
            NSRange(location: 0, length: 4)
        )
    }

    @MainActor
    func testRenameFileUpdatesDiskSelectionAndOpenDirtyDocumentWithoutExternalConflict() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.RenameFile.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let originalFile = root.appendingPathComponent("NOTES.md")
        try "# Original\n".write(to: originalFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        _ = try rootNode.loadChildren()
        let openedDoc = await model.openDocument(at: originalFile)
        XCTAssertTrue(openedDoc)

        model.text = "# Local edit\n"
        XCTAssertTrue(model.isDirty)
        let revisionBefore = model.treeRevision

        let renamed = await model.renameItem(at: originalFile, to: "RENAMED.md", presentsError: false)
        let renamedFile = root.appendingPathComponent("RENAMED.md").standardizedFileURL

        XCTAssertTrue(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedFile.path))
        XCTAssertEqual(model.documentURL, renamedFile)
        XCTAssertEqual(model.treeSelectionURL, renamedFile)
        XCTAssertEqual(model.text, "# Local edit\n")
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertGreaterThan(model.treeRevision, revisionBefore)
        XCTAssertNil(rootNode.children)

        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertEqual(model.text, "# Local edit\n")
    }

    @MainActor
    func testRenameParentFolderRemapsOpenDocumentAndSelectionWithoutExternalConflict() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.RenameFolder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let docsFolder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsFolder, withIntermediateDirectories: false)
        let originalFile = docsFolder.appendingPathComponent("NOTES.md")
        try "# Original\n".write(to: originalFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: originalFile)
        XCTAssertTrue(openedDoc)

        model.text = "# Edited inside folder\n"
        let renamed = await model.renameItem(at: docsFolder, to: "guides", presentsError: false)
        let expectedFile = root
            .appendingPathComponent("guides", isDirectory: true)
            .appendingPathComponent("NOTES.md")
            .standardizedFileURL

        XCTAssertTrue(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: docsFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedFile.path))
        XCTAssertEqual(model.documentURL, expectedFile)
        XCTAssertEqual(model.treeSelectionURL, expectedFile)
        XCTAssertEqual(model.text, "# Edited inside folder\n")
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)

        model.handleFileSystemChange(.directories([root.path: .subtree]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertEqual(model.text, "# Edited inside folder\n")
    }

    @MainActor
    func testRenameRejectsInvalidNamesSiblingCollisionsAndRootFolders() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.RenameErrors.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: fileA)
        XCTAssertTrue(openedDoc)
        let revisionBefore = model.treeRevision

        let emptyResult = await model.renameItem(at: fileA, to: "   ", presentsError: false)
        let slashResult = await model.renameItem(at: fileA, to: "sub/a.md", presentsError: false)
        let dotResult = await model.renameItem(at: fileA, to: "..", presentsError: false)
        let collisionResult = await model.renameItem(at: fileA, to: "b.md", presentsError: false)
        let rootResult = await model.renameItem(at: root, to: "renamed-root", presentsError: false)

        XCTAssertFalse(emptyResult)
        XCTAssertFalse(slashResult)
        XCTAssertFalse(dotResult)
        XCTAssertFalse(collisionResult)
        XCTAssertFalse(rootResult)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertEqual(model.documentURL, fileA.standardizedFileURL)
        XCTAssertEqual(model.treeRevision, revisionBefore)
    }

    @MainActor
    func testTrashFileAndAncestorFolderClearsAffectedContentAndRejectsRootFolder() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.Trash.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keepFile = root.appendingPathComponent("keep.md")
        let scratchFile = root.appendingPathComponent("scratch.md")
        let folder = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let nestedFile = folder.appendingPathComponent("child.md")
        try "keep".write(to: keepFile, atomically: true, encoding: .utf8)
        try "scratch".write(to: scratchFile, atomically: true, encoding: .utf8)
        try "child".write(to: nestedFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedKeep = await model.openDocument(at: keepFile)
        XCTAssertTrue(openedKeep)

        let rootTrashed = await model.trashItem(at: root, presentsError: false)
        XCTAssertFalse(rootTrashed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))

        let unrelatedTrashed = await model.trashItem(at: scratchFile, presentsError: false)
        XCTAssertTrue(unrelatedTrashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchFile.path))
        XCTAssertEqual(model.documentURL, keepFile.standardizedFileURL)

        let openedNested = await model.openDocument(at: nestedFile)
        XCTAssertTrue(openedNested)
        let folderTrashed = await model.trashItem(at: folder, presentsError: false)
        XCTAssertTrue(folderTrashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(model.tab(for: nestedFile))
        XCTAssertEqual(model.documentURL, keepFile.standardizedFileURL)
        XCTAssertEqual(model.treeSelectionURL, root.standardizedFileURL)
    }

    @MainActor
    func testSteadyStateTextEditsDoNotEmitObjectWillChange() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel()
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        model.text = "dirty-0"
        XCTAssertTrue(model.isDirty)

        var objectWillChangeCount = 0
        let changeObservation = model.objectWillChange.sink { _ in
            objectWillChangeCount += 1
        }
        var receivedTexts: [String] = []
        let textObservation = model.$text.dropFirst().sink { text in
            receivedTexts.append(text)
        }

        for index in 1...50 {
            model.text = index.isMultiple(of: 2) ? "edit-\(index)-extra" : "dirty-\(index % 10)"
        }

        XCTAssertEqual(objectWillChangeCount, 0)
        XCTAssertEqual(receivedTexts.count, 50)
        XCTAssertEqual(receivedTexts.last, "edit-50-extra")
        XCTAssertEqual(model.text, "edit-50-extra")
        XCTAssertTrue(model.isDirty)
        withExtendedLifetime(changeObservation) {}
        withExtendedLifetime(textObservation) {}
    }

    @MainActor
    func testUndoingEditBackToSavedTextClearsDirtyAndEmitsObjectWillChangeOnce() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        let original = "original content"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let model = WorkspaceModel()
        let opened = await model.openDocument(at: file)
        XCTAssertTrue(opened)

        model.text = "modified content"
        XCTAssertTrue(model.isDirty)

        var objectWillChangeCount = 0
        let changeObservation = model.objectWillChange.sink { _ in
            objectWillChangeCount += 1
        }

        model.text = original
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(objectWillChangeCount, 1)

        model.text = original
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(objectWillChangeCount, 1)
        withExtendedLifetime(changeObservation) {}
    }

    @MainActor
    func testFolderTreeCoordinatorSkipsRowScanWhenStateUnchanged() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.TreeScan.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var fileURLs: [URL] = []
        for index in 0..<20 {
            let fileURL = root.appendingPathComponent(String(format: "file-%02d.txt", index))
            try Data().write(to: fileURL)
            fileURLs.append(fileURL)
        }
        let lastFile = try XCTUnwrap(fileURLs.last)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        model.treeSelectionURL = lastFile

        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = CountingOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline

        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        XCTAssertEqual(outline.numberOfRows, 21)
        XCTAssertEqual(outline.selectedRow, 20)

        outline.inspectedRows.removeAll()
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        XCTAssertEqual(outline.selectedRow, 20)
        XCTAssertEqual(outline.inspectedRows, [20])
    }

    @MainActor
    func testSteadyStateEditsBenchmarkOn5MiBDocumentWith500ExpandedRows() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FolbiCoreTests.SteadyStateBenchmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for index in 0..<500 {
            let fileURL = root.appendingPathComponent(String(format: "file-%03d.txt", index))
            try Data().write(to: fileURL)
        }
        let largeFile = root.appendingPathComponent("zzz-large.txt")
        let basePayload = String(repeating: "a", count: DocumentIO.maximumDocumentBytes - 1_024)
        try basePayload.write(to: largeFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: largeFile)
        XCTAssertTrue(openedDoc)

        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = CountingOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline

        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )
        XCTAssertEqual(outline.numberOfRows, 502)
        XCTAssertEqual(outline.selectedRow, 501)

        let editA = basePayload + "x"
        let editB = basePayload + "xy"
        model.text = editA
        XCTAssertTrue(model.isDirty)

        var objectWillChangeCount = 0
        let changeObservation = model.objectWillChange.sink { _ in
            objectWillChangeCount += 1
        }
        var textEmissionCount = 0
        let textObservation = model.$text.dropFirst().sink { _ in
            textEmissionCount += 1
        }
        outline.inspectedRows.removeAll()

        let clock = ContinuousClock()
        let start = clock.now
        for iteration in 0..<200 {
            model.text = iteration.isMultiple(of: 2) ? editB : editA
            coordinator.update(
                roots: model.roots,
                revision: model.treeRevision,
                selectedURL: model.treeSelectionURL,
                usesBrandSkin: false
            )
            _ = EditorThemes.effectiveTheme(
                selected: model.selectedTheme,
                appearanceMode: .dark,
                colorScheme: .dark
            )
        }
        let elapsed = start.duration(to: clock.now)

        XCTAssertEqual(objectWillChangeCount, 0)
        XCTAssertEqual(textEmissionCount, 200)
        XCTAssertEqual(outline.inspectedRows.count, 200)
        XCTAssertLessThan(elapsed, .milliseconds(500))
        withExtendedLifetime(changeObservation) {}
        withExtendedLifetime(textObservation) {}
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
        let deadline = clock.now.advanced(by: .seconds(30))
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
}

private final class CountingOutlineView: NSOutlineView {
    var inspectedRows: [Int] = []

    override func item(atRow row: Int) -> Any? {
        inspectedRows.append(row)
        return super.item(atRow: row)
    }
}
