import AppKit
import XCTest
@testable import Folbi

@MainActor
final class FileRenameAndTrashTests: XCTestCase {
    func testInlineRenameSelectionHighlightsStemForFilesAndFullNameForDirectoriesAndDotfiles() {
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "NOTES.md", isDirectory: false),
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
            InlineRenameSelection.selectedRange(for: "README", isDirectory: false),
            NSRange(location: 0, length: 6)
        )
        XCTAssertEqual(
            InlineRenameSelection.selectedRange(for: "v1.2", isDirectory: true),
            NSRange(location: 0, length: 4)
        )
    }

    func testRenameFileUpdatesDiskPathSelectionAndDirtyDocumentWithoutExternalConflict() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("NOTES.md")
        try "# Initial\n".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await env.model.openFile(at: file)
        XCTAssertTrue(openedDoc)

        env.model.text = "# Unsaved edit\n"
        XCTAssertTrue(env.model.isDirty)

        let renamed = await env.model.renameItem(at: file, to: "GUIDE.md", presentsError: false)
        let renamedURL = env.root.appendingPathComponent("GUIDE.md").standardizedFileURL

        XCTAssertTrue(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedURL.path))
        XCTAssertEqual(env.model.documentURL, renamedURL)
        XCTAssertEqual(env.model.treeSelectionURL, renamedURL)
        XCTAssertEqual(env.model.text, "# Unsaved edit\n")
        XCTAssertTrue(env.model.isDirty)
        XCTAssertEqual(env.model.externalDocumentState, .synced)

        let saved = await env.model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(env.model.externalDocumentState, .synced)
        XCTAssertEqual(try String(contentsOf: renamedURL, encoding: .utf8), "# Unsaved edit\n")
    }

    func testRenameRejectsRootFolderInvalidNameAndCollision() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let fileA = env.root.appendingPathComponent("a.md")
        let fileB = env.root.appendingPathComponent("b.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let rootRenamed = await env.model.renameItem(at: env.root, to: "other", presentsError: false)
        XCTAssertFalse(rootRenamed)

        let invalidRenamed = await env.model.renameItem(at: fileA, to: "bad/name.md", presentsError: false)
        XCTAssertFalse(invalidRenamed)

        let collisionRenamed = await env.model.renameItem(at: fileA, to: "b.md", presentsError: false)
        XCTAssertFalse(collisionRenamed)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "A")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "B")
    }

    func testTrashFileCapturesResultingURLShowsBannerAndClearsDirtyDocumentWithoutConflict() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("scratch.md")
        try "draft".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await env.model.openFile(at: file)
        XCTAssertTrue(openedDoc)

        env.model.text = "unsaved draft"
        XCTAssertTrue(env.model.isDirty)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(env.model.documentURL)
        XCTAssertFalse(env.model.isDirty)
        XCTAssertEqual(env.model.externalDocumentState, .synced)
        XCTAssertEqual(env.model.treeSelectionURL, env.root)

        let record = try XCTUnwrap(env.model.pendingTrashUndo)
        XCTAssertEqual(record.itemName, "scratch.md")
        XCTAssertEqual(record.originalURL, file.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.trashedURL.path))
    }

    func testUndoTrashRestoresItemReselectsAndRecoversDirtyBuffer() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("scratch.md")
        try "disk content".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await env.model.openFile(at: file)
        XCTAssertTrue(openedDoc)
        env.model.text = "unsaved buffer"

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        let record = try XCTUnwrap(env.model.pendingTrashUndo)

        let restored = await env.model.undoTrash(record, presentsError: false)
        XCTAssertTrue(restored)
        XCTAssertNil(env.model.pendingTrashUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.trashedURL.path))
        XCTAssertEqual(env.model.treeSelectionURL, file.standardizedFileURL)
        XCTAssertEqual(env.model.documentURL, file.standardizedFileURL)
        XCTAssertEqual(env.model.text, "unsaved buffer")
        XCTAssertTrue(env.model.isDirty)
        XCTAssertEqual(env.model.externalDocumentState, .synced)
    }

    func testUndoTrashFolderReopensDescendantDocumentAndRestoresDirtyBuffer() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let folder = env.root.appendingPathComponent("Drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("notes.md")
        try "disk content".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await env.model.openFile(at: file)
        XCTAssertTrue(openedDoc)
        env.model.text = "unsaved folder edit"
        XCTAssertTrue(env.model.isDirty)

        let trashed = await env.model.trashItem(at: folder, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(env.model.documentURL)
        let record = try XCTUnwrap(env.model.pendingTrashUndo)

        let restored = await env.model.undoTrash(record, presentsError: false)
        XCTAssertTrue(restored)
        XCTAssertNil(env.model.pendingTrashUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(env.model.documentURL, file.standardizedFileURL)
        XCTAssertEqual(env.model.text, "unsaved folder edit")
        XCTAssertTrue(env.model.isDirty)
        XCTAssertEqual(env.model.externalDocumentState, .synced)

        let trashedAgain = await env.model.trashItem(at: folder, presentsError: false)
        XCTAssertTrue(trashedAgain)
        XCTAssertNil(env.model.documentURL)

        env.model.sidebarUndoManager.undo()
        await env.model.waitForTrashRestoreReopen()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(env.model.documentURL, file.standardizedFileURL)
        XCTAssertEqual(env.model.text, "unsaved folder edit")
        XCTAssertTrue(env.model.isDirty)
    }

    func testUndoTrashFailsSafelyWhenOriginalPathIsOccupied() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("scratch.md")
        try "original".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        let record = try XCTUnwrap(env.model.pendingTrashUndo)

        try "replacement".write(to: file, atomically: true, encoding: .utf8)

        let restored = await env.model.undoTrash(record, presentsError: false)
        XCTAssertFalse(restored)
        XCTAssertNil(env.model.pendingTrashUndo)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "replacement")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.trashedURL.path))
    }

    func testUndoTrashFailsSafelyWhenTrashedItemWasEmptied() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("scratch.md")
        try "original".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        let record = try XCTUnwrap(env.model.pendingTrashUndo)

        try FileManager.default.removeItem(at: record.trashedURL)

        let restored = await env.model.undoTrash(record, presentsError: false)
        XCTAssertFalse(restored)
        XCTAssertNil(env.model.pendingTrashUndo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTrashUndoBannerAutoDismissesAfterTimeout() async throws {
        let env = try makeEnvironment(trashUndoDuration: .milliseconds(80))
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("temp.md")
        try "temp".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertNotNil(env.model.pendingTrashUndo)

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertNil(env.model.pendingTrashUndo)
    }

    func testTrashUndoBannerClearsOnRootSwitchAndAffectedRootRemoval() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let otherRoot = env.baseDirectory.appendingPathComponent("OtherRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let fileA = env.root.appendingPathComponent("a.md")
        let fileB = env.root.appendingPathComponent("b.md")
        try "a".write(to: fileA, atomically: true, encoding: .utf8)
        try "b".write(to: fileB, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let trashedA = await env.model.trashItem(at: fileA, presentsError: false)
        XCTAssertTrue(trashedA)
        XCTAssertNotNil(env.model.pendingTrashUndo)

        let switched = await env.model.openRootFolder(otherRoot, presentsError: false)
        XCTAssertTrue(switched)
        XCTAssertNil(env.model.pendingTrashUndo)

        XCTAssertTrue(env.model.addRootFolder(env.root, presentsError: false))
        let trashedB = await env.model.trashItem(at: fileB, presentsError: false)
        XCTAssertTrue(trashedB)
        XCTAssertNotNil(env.model.pendingTrashUndo)

        let removed = await env.model.removeRootFolder(env.root)
        XCTAssertTrue(removed)
        XCTAssertNil(env.model.pendingTrashUndo)
    }

    func testTrashRejectsRootFolder() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        XCTAssertTrue(env.model.isRootFolder(env.root))
        XCTAssertFalse(env.model.canModifySelectedTreeItem)

        let trashed = await env.model.trashItem(at: env.root, presentsError: false)
        XCTAssertFalse(trashed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.root.path))
        XCTAssertNil(env.model.pendingTrashUndo)
    }

    func testSidebarUndoManagerReversesRenameAndTrashActions() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("notes.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let renamed = await env.model.renameItem(at: file, to: "renamed.md", presentsError: false)
        let renamedURL = env.root.appendingPathComponent("renamed.md").standardizedFileURL
        XCTAssertTrue(renamed)
        XCTAssertTrue(env.model.sidebarUndoManager.canUndo)

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamedURL.path))

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(env.model.treeSelectionURL, file.standardizedFileURL)
    }

    func testBannerUndoPopsSidebarUndoStackSoNextUndoRevertsPriorRename() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let fileA = env.root.appendingPathComponent("a.md")
        let fileB = env.root.appendingPathComponent("b.md")
        let fileC = env.root.appendingPathComponent("c.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "C".write(to: fileC, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let renamed = await env.model.renameItem(at: fileA, to: "b.md", presentsError: false)
        XCTAssertTrue(renamed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        let trashed = await env.model.trashItem(at: fileC, presentsError: false)
        XCTAssertTrue(trashed)
        let record = try XCTUnwrap(env.model.pendingTrashUndo)

        let restored = await env.model.undoTrash(record, presentsError: false)
        XCTAssertTrue(restored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileC.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path))
    }

    func testRenameAfterTrashClearsPendingTrashUndoBanner() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let fileA = env.root.appendingPathComponent("a.md")
        let fileB = env.root.appendingPathComponent("b.md")
        let fileC = env.root.appendingPathComponent("c.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "C".write(to: fileC, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let trashed = await env.model.trashItem(at: fileC, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertNotNil(env.model.pendingTrashUndo)

        let renamed = await env.model.renameItem(at: fileA, to: "b.md", presentsError: false)
        XCTAssertTrue(renamed)
        XCTAssertNil(env.model.pendingTrashUndo)

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileC.path))

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileC.path))
    }

    func testSidebarUndoManagerRedoReTrashesItemWithFreshUndoEntry() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("notes.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        let firstRecord = try XCTUnwrap(env.model.pendingTrashUndo)

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(env.model.sidebarUndoManager.canRedo)

        env.model.sidebarUndoManager.redo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(env.model.sidebarUndoManager.canUndo)
        let secondRecord = try XCTUnwrap(env.model.pendingTrashUndo)
        XCTAssertNotEqual(secondRecord.id, firstRecord.id)
        XCTAssertNotEqual(secondRecord.trashedURL, firstRecord.trashedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondRecord.trashedURL.path))

        env.model.sidebarUndoManager.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondRecord.trashedURL.path))
    }

    func testTrashRedoPromptsBeforeDiscardingUnsavedEditsOnRestoredFile() async throws {
        var promptCount = 0
        let env = try makeEnvironment(abandonDocumentPrompt: { _, _ in
            promptCount += 1
            return .cancel
        })
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("notes.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await env.model.openFile(at: file)
        XCTAssertTrue(openedDoc)

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)

        env.model.sidebarUndoManager.undo()
        await env.model.waitForTrashRestoreReopen()
        XCTAssertEqual(env.model.documentURL, file.standardizedFileURL)

        env.model.text = "unsaved edit after restore"
        XCTAssertTrue(env.model.isDirty)

        env.model.sidebarUndoManager.redo()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(promptCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(env.model.documentURL, file.standardizedFileURL)
        XCTAssertEqual(env.model.text, "unsaved edit after restore")
        XCTAssertTrue(env.model.isDirty)
    }

    func testAppDelegateValidatesAndDispatchesSidebarUndoAndRedo() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let file = env.root.appendingPathComponent("notes.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let openedRoot = await env.model.openRootFolder(env.root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let delegate = AppDelegate()
        let undoItem = NSMenuItem(title: "Undo", action: #selector(AppDelegate.undo(_:)), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(AppDelegate.redo(_:)), keyEquivalent: "Z")
        let unrelatedItem = NSMenuItem(title: "Other", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")

        XCTAssertFalse(delegate.validateMenuItem(undoItem, for: env.model))
        XCTAssertFalse(delegate.validateMenuItem(redoItem, for: env.model))
        XCTAssertFalse(delegate.validateMenuItem(unrelatedItem, for: env.model))

        let trashed = await env.model.trashItem(at: file, presentsError: false)
        XCTAssertTrue(trashed)
        XCTAssertTrue(delegate.validateMenuItem(undoItem, for: env.model))
        XCTAssertEqual(undoItem.title, env.model.sidebarUndoManager.undoMenuItemTitle)
        XCTAssertFalse(delegate.validateMenuItem(redoItem, for: env.model))

        delegate.performUndo(for: env.model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(delegate.validateMenuItem(undoItem, for: env.model))
        XCTAssertTrue(delegate.validateMenuItem(redoItem, for: env.model))
        XCTAssertEqual(redoItem.title, env.model.sidebarUndoManager.redoMenuItemTitle)

        delegate.performRedo(for: env.model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(delegate.validateMenuItem(undoItem, for: env.model))
    }

    private struct TestEnvironment {
        let baseDirectory: URL
        let root: URL
        let trashDirectory: URL
        let suiteName: String
        let model: WorkspaceModel

        func cleanup() {
            try? FileManager.default.removeItem(at: baseDirectory)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeEnvironment(
        trashUndoDuration: Duration = .seconds(5),
        abandonDocumentPrompt: @escaping @MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision = { _, _ in .discard }
    ) throws -> TestEnvironment {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolbiRenameTrashTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let root = baseDirectory.appendingPathComponent("Workspace", isDirectory: true)
        let trashDirectory = baseDirectory.appendingPathComponent("SimulatedTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)

        let suiteName = "FileRenameAndTrashTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            trashItemHandler: { sourceURL in
                let destination = trashDirectory.appendingPathComponent("\(UUID().uuidString)-\(sourceURL.lastPathComponent)")
                try FileManager.default.moveItem(at: sourceURL, to: destination)
                return destination
            },
            trashUndoDuration: trashUndoDuration,
            abandonDocumentPrompt: abandonDocumentPrompt
        )
        return TestEnvironment(
            baseDirectory: baseDirectory,
            root: root.standardizedFileURL,
            trashDirectory: trashDirectory.standardizedFileURL,
            suiteName: suiteName,
            model: model
        )
    }
}
