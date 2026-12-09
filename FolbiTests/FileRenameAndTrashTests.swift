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
        XCTAssertFalse(env.model.hasExternalConflict)

        let saved = await env.model.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(env.model.hasExternalConflict)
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
        XCTAssertFalse(env.model.hasExternalConflict)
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
        XCTAssertFalse(env.model.hasExternalConflict)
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

    private func makeEnvironment(trashUndoDuration: Duration = .seconds(5)) throws -> TestEnvironment {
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
            abandonDocumentPrompt: { _ in .discard }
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
