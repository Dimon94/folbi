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
        XCTAssertTrue(model.openRootFolder(root, presentsError: false))
        let node = try XCTUnwrap(model.roots.first)
        XCTAssertEqual(try node.loadChildren().map(\.url), [file])
        XCTAssertTrue(model.openDocument(at: file))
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
        XCTAssertTrue(model.openDocument(at: file))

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
        XCTAssertTrue(model.openDocument(at: file))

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
