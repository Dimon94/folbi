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
}
