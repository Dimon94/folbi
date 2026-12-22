import AppKit
import XCTest
@testable import Folbi

@MainActor
final class SidebarFileLifecycleTests: XCTestCase {
    func testFilenameStemSelectionSelectsStemForFilesAndFullNameForDirectoriesAndDotfiles() {
        XCTAssertEqual(FilenameStemSelection.range(for: "INDEX.md", isDirectory: false), NSRange(location: 0, length: 5))
        XCTAssertEqual(FilenameStemSelection.range(for: "archive.tar.gz", isDirectory: false), NSRange(location: 0, length: 11))
        XCTAssertEqual(FilenameStemSelection.range(for: ".gitignore", isDirectory: false), NSRange(location: 0, length: 10))
        XCTAssertEqual(FilenameStemSelection.range(for: ".eslintrc.json", isDirectory: false), NSRange(location: 0, length: 9))
        XCTAssertEqual(FilenameStemSelection.range(for: "Makefile", isDirectory: false), NSRange(location: 0, length: 8))
        XCTAssertEqual(FilenameStemSelection.range(for: "trailing.", isDirectory: false), NSRange(location: 0, length: 9))
        XCTAssertEqual(FilenameStemSelection.range(for: "v1.2", isDirectory: true), NSRange(location: 0, length: 4))
        XCTAssertEqual(FilenameStemSelection.range(for: "笔记.md", isDirectory: false), NSRange(location: 0, length: 2))
    }

    func testRenameOpenDirtyDocumentPreservesBufferAndAvoidsExternalConflict() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("NOTES.md")
        let renamed = root.appendingPathComponent("README.md")
        try "# Original\n".write(to: original, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: original)
        XCTAssertTrue(openedDoc)
        model.text = "# Unsaved local edit\n"
        XCTAssertTrue(model.isDirty)

        let didRename = await model.renameItem(at: original, to: "README.md", presentsError: false)
        XCTAssertTrue(didRename)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertEqual(model.documentURL, renamed.standardizedFileURL)
        XCTAssertEqual(model.treeSelectionURL, renamed.standardizedFileURL)
        XCTAssertEqual(model.text, "# Unsaved local edit\n")
        XCTAssertTrue(model.isDirty)

        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(model.externalDocumentState, .synced)
        XCTAssertEqual(model.text, "# Unsaved local edit\n")
        XCTAssertTrue(model.isDirty)
    }

    func testRenameFileExtensionReEvaluatesWorkspaceContent() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let textFile = root.appendingPathComponent("draft.txt")
        let pdfFile = root.appendingPathComponent("draft.pdf")
        try "hello".write(to: textFile, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openFile(at: textFile)
        XCTAssertTrue(openedDoc)
        XCTAssertEqual(model.currentContent, .document(textFile.standardizedFileURL))

        let toPDF = await model.renameItem(at: textFile, to: "draft.pdf", presentsError: false)
        XCTAssertTrue(toPDF)
        XCTAssertEqual(model.currentContent, .readOnlyPreview(pdfFile.standardizedFileURL, .pdf))
        XCTAssertNil(model.documentURL)

        let backToText = await model.renameItem(at: pdfFile, to: "draft.txt", presentsError: false)
        XCTAssertTrue(backToText)
        XCTAssertEqual(model.currentContent, .document(textFile.standardizedFileURL))
        XCTAssertEqual(model.text, "hello")
    }

    func testRenameFolderContainingOpenDocumentRemapsDocumentAndSelection() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let subfolder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let doc = subfolder.appendingPathComponent("todo.md")
        try "item 1".write(to: doc, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: doc)
        XCTAssertTrue(openedDoc)
        model.text = "item 1\nitem 2"

        let didRename = await model.renameItem(at: subfolder, to: "docs", presentsError: false)
        XCTAssertTrue(didRename)
        let expectedDoc = root.appendingPathComponent("docs", isDirectory: true).appendingPathComponent("todo.md").standardizedFileURL
        XCTAssertEqual(model.documentURL, expectedDoc)
        XCTAssertEqual(model.treeSelectionURL, expectedDoc)
        XCTAssertEqual(model.text, "item 1\nitem 2")
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.externalDocumentState, .synced)
    }

    func testRenameRejectsInvalidNamesSiblingCollisionsAndRootFolder() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "a".write(to: fileA, atomically: true, encoding: .utf8)
        try "b".write(to: fileB, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        XCTAssertFalse(model.canModifySelectedTreeItem)

        let renamedRoot = await model.renameItem(at: root, to: "other", presentsError: false)
        XCTAssertFalse(renamedRoot)

        let renamedEmpty = await model.renameItem(at: fileA, to: "   ", presentsError: false)
        XCTAssertFalse(renamedEmpty)

        let renamedSlash = await model.renameItem(at: fileA, to: "dir/a.md", presentsError: false)
        XCTAssertFalse(renamedSlash)

        let renamedCollision = await model.renameItem(at: fileA, to: "b.md", presentsError: false)
        XCTAssertFalse(renamedCollision)

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
    }

    func testTrashOpenFileAndAncestorFolderClearsContentAndSelectsParent() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appendingPathComponent("scratch.md")
        try "scratch".write(to: scratch, atomically: true, encoding: .utf8)
        let folder = root.appendingPathComponent("temp", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let nested = folder.appendingPathComponent("nested.md")
        try "nested".write(to: nested, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        XCTAssertFalse(model.canModifySelectedTreeItem)

        let trashedRoot = await model.trashItem(at: root, presentsError: false)
        XCTAssertFalse(trashedRoot)

        let openedScratch = await model.openDocument(at: scratch)
        XCTAssertTrue(openedScratch)
        XCTAssertTrue(model.canModifySelectedTreeItem)

        let trashedScratch = await model.trashSelectedItem(presentsError: false)
        XCTAssertTrue(trashedScratch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertNil(model.currentContent)
        XCTAssertEqual(model.treeSelectionURL, root.standardizedFileURL)

        let openedNested = await model.openDocument(at: nested)
        XCTAssertTrue(openedNested)
        let trashedFolder = await model.trashItem(at: folder, presentsError: false)
        XCTAssertTrue(trashedFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(model.currentContent)
        XCTAssertEqual(model.treeSelectionURL, root.standardizedFileURL)
    }

    func testContextMenuIncludesRenameAndTrashOnlyForNonRootItems() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let rootNode = try XCTUnwrap(model.roots.first)
        let fileNode = try XCTUnwrap(try rootNode.loadChildren().first)

        let coordinator = FolderTreeView.Coordinator(model: model)
        coordinator.update(roots: model.roots, revision: model.treeRevision, selectedURL: model.treeSelectionURL, usesBrandSkin: false)

        let rootTitles = coordinator.contextMenu(for: rootNode).items.map(\.title)
        XCTAssertTrue(rootTitles.contains("从侧边栏移除"))
        XCTAssertFalse(rootTitles.contains("重命名"))
        XCTAssertFalse(rootTitles.contains("移到废纸篓"))

        let fileTitles = coordinator.contextMenu(for: fileNode).items.map(\.title)
        XCTAssertFalse(fileTitles.contains("从侧边栏移除"))
        XCTAssertTrue(fileTitles.contains("重命名"))
        XCTAssertTrue(fileTitles.contains("移到废纸篓"))
    }

    private func makeModel() -> WorkspaceModel {
        let suiteName = "SidebarFileLifecycleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
