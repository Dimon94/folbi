import AppKit
import XCTest
@testable import Folbi

final class WorkspaceSessionStoreTests: XCTestCase {
    func testRoundTripSerializationForAllSplitModes() throws {
        let directory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("nested/workspace-session.json")
        let store = WorkspaceSessionStore(fileURL: fileURL)

        let snapshots: [WorkspaceSessionSnapshot] = [
            WorkspaceSessionSnapshot(
                rootFolderPaths: ["/tmp/root-a"],
                openTabPaths: ["/tmp/root-a/a.swift"],
                primaryTabPath: "/tmp/root-a/a.swift",
                focusedPane: .primary,
                splitMode: .single,
                splitOrientation: .horizontal
            ),
            WorkspaceSessionSnapshot(
                rootFolderPaths: ["/tmp/root-a", "/tmp/root-b"],
                openTabPaths: ["/tmp/root-a/a.swift", "/tmp/root-b/b.swift"],
                primaryTabPath: "/tmp/root-a/a.swift",
                focusedPane: .secondary,
                splitMode: .splitTabs(secondaryTabPath: "/tmp/root-b/b.swift", orientation: .vertical),
                splitOrientation: .vertical
            ),
            WorkspaceSessionSnapshot(
                rootFolderPaths: ["/tmp/root-a"],
                openTabPaths: ["/tmp/root-a/README.md"],
                primaryTabPath: "/tmp/root-a/README.md",
                focusedPane: .primary,
                splitMode: .markdownPreview(orientation: .horizontal),
                splitOrientation: .horizontal
            ),
        ]

        for snapshot in snapshots {
            XCTAssertTrue(store.saveSync(snapshot))
            XCTAssertEqual(store.load(), snapshot)
        }
    }

    func testSchemaVersionMismatchReturnsNil() throws {
        let directory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("workspace-session.json")
        let store = WorkspaceSessionStore(fileURL: fileURL)

        let futureSnapshot = WorkspaceSessionSnapshot(
            schemaVersion: WorkspaceSessionSnapshot.currentSchemaVersion + 1,
            rootFolderPaths: ["/tmp/root"],
            openTabPaths: ["/tmp/root/a.swift"],
            primaryTabPath: "/tmp/root/a.swift",
            focusedPane: .primary,
            splitMode: .single,
            splitOrientation: .horizontal
        )
        XCTAssertTrue(store.saveSync(futureSnapshot))
        XCTAssertNil(store.load())
    }

    func testCorruptOrMissingFileReturnsNil() throws {
        let directory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("workspace-session.json")
        let store = WorkspaceSessionStore(fileURL: fileURL)

        XCTAssertNil(store.load())

        try Data("{ invalid json".utf8).write(to: fileURL)
        XCTAssertNil(store.load())
    }
}

@MainActor
final class WorkspaceSessionRestorationTests: XCTestCase {
    func testRestoresRootsOrderedTabsActiveSelectionFocusedPaneAndSplitLayout() async throws {
        let fixture = try makeFixture()
        let rootA = try fixture.folder("A")
        let rootB = try fixture.folder("B")
        let file1 = try fixture.file("one.swift", in: rootA, content: "let one = 1\n")
        let file2 = try fixture.file("two.swift", in: rootA, content: "let two = 2\n")
        let file3 = try fixture.file("three.swift", in: rootB, content: "let three = 3\n")

        let model = fixture.makeModel()
        let openedA = await model.openRootFolder(rootA, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(model.addRootFolder(rootB, presentsError: false))
        let opened1 = await model.openFile(at: file1)
        let opened2 = await model.openFile(at: file2)
        let opened3 = await model.openFile(at: file3)
        XCTAssertTrue(opened1)
        XCTAssertTrue(opened2)
        XCTAssertTrue(opened3)

        let tab1 = try XCTUnwrap(model.tab(for: file1))
        let tab3 = try XCTUnwrap(model.tab(for: file3))
        model.selectTab(id: tab1.id)
        model.openTabInSecondaryPane(id: tab3.id)
        model.toggleSplitOrientation()
        model.focusPane(.secondary)
        model.cleanupForWindowClose()

        let restored = fixture.makeModel()
        await restored.restoreRootFoldersAtLaunch()

        XCTAssertEqual(restored.roots.map(\.url), [rootA, rootB])
        XCTAssertEqual(restored.tabs.map(\.url), [file1, file2, file3])
        XCTAssertEqual(restored.primaryTab?.url, file1)
        XCTAssertEqual(restored.secondaryTab?.url, file3)
        XCTAssertEqual(restored.focusedPane, .secondary)
        XCTAssertEqual(restored.splitOrientation, .vertical)
        XCTAssertEqual(
            restored.splitMode,
            .splitTabs(secondaryTabID: try XCTUnwrap(restored.tab(for: file3)).id, orientation: .vertical)
        )
    }

    func testRestoresMarkdownPreviewSplitAndDowngradesWhenNonMarkdown() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Docs")
        let readme = try fixture.file("README.md", in: root, content: "# Hello\n")
        let code = try fixture.file("main.swift", in: root, content: "print(1)\n")

        let model = fixture.makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        let openedReadme = await model.openFile(at: readme)
        XCTAssertTrue(openedRoot)
        XCTAssertTrue(openedReadme)
        let readmeTab = try XCTUnwrap(model.tab(for: readme))
        model.openTabInSecondaryPane(id: readmeTab.id)
        model.toggleSplitOrientation()
        model.flushWorkspaceSession()

        let restoredMarkdown = fixture.makeModel()
        await restoredMarkdown.restoreRootFoldersAtLaunch()

        XCTAssertEqual(restoredMarkdown.primaryTab?.url, readme)
        XCTAssertEqual(restoredMarkdown.splitMode, .markdownPreview(orientation: .vertical))
        XCTAssertEqual(restoredMarkdown.splitOrientation, .vertical)
        XCTAssertEqual(restoredMarkdown.focusedPane, .primary)

        let invalidPreviewSnapshot = WorkspaceSessionSnapshot(
            rootFolderPaths: [root.path],
            openTabPaths: [code.path],
            primaryTabPath: code.path,
            focusedPane: .primary,
            splitMode: .markdownPreview(orientation: .vertical),
            splitOrientation: .vertical
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(invalidPreviewSnapshot))

        let downgraded = fixture.makeModel()
        await downgraded.restoreRootFoldersAtLaunch()

        XCTAssertEqual(downgraded.primaryTab?.url, code)
        XCTAssertEqual(downgraded.splitMode, .single)
        XCTAssertEqual(downgraded.focusedPane, .primary)
    }

    func testSkipsDeletedAndUnreadableFilesSilentlyAndDowngradesSplit() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Project")
        let surviving = try fixture.file("keep.swift", in: root, content: "let keep = true\n")
        let deleted = try fixture.file("gone.swift", in: root, content: "let gone = true\n")
        let nonUTF8 = root.appendingPathComponent("binary.txt")
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: nonUTF8)

        let snapshot = WorkspaceSessionSnapshot(
            rootFolderPaths: [root.path],
            openTabPaths: [surviving.path, deleted.path, nonUTF8.path],
            primaryTabPath: surviving.path,
            focusedPane: .secondary,
            splitMode: .splitTabs(secondaryTabPath: deleted.path, orientation: .horizontal),
            splitOrientation: .horizontal
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(snapshot))
        try FileManager.default.removeItem(at: deleted)

        var presentedErrors = 0
        let restored = fixture.makeModel(errorPresenter: { _, _ in
            presentedErrors += 1
        })
        await restored.restoreRootFoldersAtLaunch()

        XCTAssertEqual(presentedErrors, 0)
        XCTAssertEqual(restored.roots.map(\.url), [root])
        XCTAssertEqual(restored.tabs.map(\.url), [surviving])
        XCTAssertEqual(restored.primaryTab?.url, surviving)
        XCTAssertEqual(restored.splitMode, .single)
        XCTAssertEqual(restored.focusedPane, .primary)
    }

    func testDeletingAllFilesRendersEmptyEditorWithRootsPreserved() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Project")
        let fileA = try fixture.file("a.swift", in: root, content: "a")
        let fileB = try fixture.file("b.swift", in: root, content: "b")

        let snapshot = WorkspaceSessionSnapshot(
            rootFolderPaths: [root.path],
            openTabPaths: [fileA.path, fileB.path],
            primaryTabPath: fileA.path,
            focusedPane: .primary,
            splitMode: .splitTabs(secondaryTabPath: fileB.path, orientation: .horizontal),
            splitOrientation: .horizontal
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(snapshot))
        try FileManager.default.removeItem(at: fileA)
        try FileManager.default.removeItem(at: fileB)

        var presentedErrors = 0
        let restored = fixture.makeModel(errorPresenter: { _, _ in
            presentedErrors += 1
        })
        await restored.restoreRootFoldersAtLaunch()

        XCTAssertEqual(presentedErrors, 0)
        XCTAssertEqual(restored.roots.map(\.url), [root])
        XCTAssertTrue(restored.tabs.isEmpty)
        XCTAssertNil(restored.primaryTab)
        XCTAssertEqual(restored.splitMode, .single)
    }

    func testDeduplicatesTabPathsAndSkipsFilesOutsideRestoredRoots() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("InRoot")
        let outsideRoot = try fixture.folder("Outside")
        let insideFile = try fixture.file("inside.swift", in: root, content: "in")
        let outsideFile = try fixture.file("outside.swift", in: outsideRoot, content: "out")

        let duplicatePath = root.path + "/./inside.swift"
        let snapshot = WorkspaceSessionSnapshot(
            rootFolderPaths: [root.path],
            openTabPaths: [insideFile.path, duplicatePath, outsideFile.path],
            primaryTabPath: duplicatePath,
            focusedPane: .primary,
            splitMode: .single,
            splitOrientation: .horizontal
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(snapshot))

        let restored = fixture.makeModel()
        await restored.restoreRootFoldersAtLaunch()

        XCTAssertEqual(restored.tabs.map(\.url), [insideFile])
        XCTAssertEqual(restored.primaryTab?.url, insideFile)
    }

    func testOptOutPreferenceRestoresRootsWithoutReopeningTabsOrSplit() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Project")
        let fileA = try fixture.file("a.swift", in: root, content: "a")
        let fileB = try fixture.file("b.swift", in: root, content: "b")

        let snapshot = WorkspaceSessionSnapshot(
            rootFolderPaths: [root.path],
            openTabPaths: [fileA.path, fileB.path],
            primaryTabPath: fileA.path,
            focusedPane: .secondary,
            splitMode: .splitTabs(secondaryTabPath: fileB.path, orientation: .vertical),
            splitOrientation: .vertical
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(snapshot))
        fixture.defaults.set(false, forKey: WorkspaceSessionPreferences.restoreSessionAtLaunchKey)

        let restored = fixture.makeModel()
        await restored.restoreRootFoldersAtLaunch()

        XCTAssertEqual(restored.roots.map(\.url), [root])
        XCTAssertTrue(restored.tabs.isEmpty)
        XCTAssertNil(restored.primaryTab)
        XCTAssertEqual(restored.splitMode, .single)
    }

    func testCorruptSessionFallsBackToStoredRootFolderPathsAndRecentFolders() async throws {
        let fixture = try makeFixture()
        let rootFromRoots = try fixture.folder("FromRoots")
        let rootFromRecent = try fixture.folder("FromRecent")

        try Data("not-json".utf8).write(to: fixture.sessionFileURL)
        fixture.recentStore.saveRootFolderPaths([rootFromRoots.path])
        fixture.recentStore.save(RecentFolderList(paths: [rootFromRecent.path]))

        let restoredFromRoots = fixture.makeModel()
        await restoredFromRoots.restoreRootFoldersAtLaunch()
        XCTAssertEqual(restoredFromRoots.roots.map(\.url), [rootFromRoots])
        XCTAssertTrue(restoredFromRoots.tabs.isEmpty)

        fixture.defaults.removeObject(forKey: "rootFolderPaths")
        let futureSnapshot = WorkspaceSessionSnapshot(
            schemaVersion: 999,
            rootFolderPaths: [rootFromRoots.path],
            openTabPaths: [],
            primaryTabPath: nil,
            focusedPane: .primary,
            splitMode: .single,
            splitOrientation: .horizontal
        )
        XCTAssertTrue(fixture.sessionStore.saveSync(futureSnapshot))

        let restoredFromRecent = fixture.makeModel()
        await restoredFromRecent.restoreRootFoldersAtLaunch()
        XCTAssertEqual(restoredFromRecent.roots.map(\.url), [rootFromRecent])
    }

    func testSecondaryWindowStartsCleanAndDoesNotOverwritePersistedSession() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("Primary")
        let file = try fixture.file("main.swift", in: root, content: "let x = 1\n")

        let primary = fixture.makeModel(restoresPersistedRootsAtLaunch: true)
        let openedRoot = await primary.openRootFolder(root, presentsError: false)
        let openedFile = await primary.openFile(at: file)
        XCTAssertTrue(openedRoot)
        XCTAssertTrue(openedFile)
        primary.flushWorkspaceSession()

        let expectedSnapshot = try XCTUnwrap(fixture.sessionStore.load())
        let secondary = fixture.makeModel(restoresPersistedRootsAtLaunch: false)
        await secondary.restoreRootFoldersAtLaunch()
        XCTAssertTrue(secondary.roots.isEmpty)
        XCTAssertTrue(secondary.tabs.isEmpty)

        secondary.cleanupForWindowClose()
        XCTAssertEqual(fixture.sessionStore.load(), expectedSnapshot)
    }

    func testApplicationTerminationFlushesSessionSnapshot() async throws {
        let fixture = try makeFixture()
        let root = try fixture.folder("AppQuit")
        let file = try fixture.file("quit.swift", in: root, content: "let q = 1\n")

        let model = fixture.makeModel(sessionSaveDebounce: .seconds(60))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        let openedFile = await model.openFile(at: file)
        XCTAssertTrue(openedRoot)
        XCTAssertTrue(openedFile)

        let registry = WorkspaceWindowRegistry()
        registry.register(model)
        let delegate = AppDelegate(registry: registry)
        let reply = delegate.handleTermination(for: [model]) { _ in
            XCTFail("clean workspace should terminate immediately")
        }
        XCTAssertEqual(reply, .terminateNow)

        let saved = try XCTUnwrap(fixture.sessionStore.load())
        XCTAssertEqual(saved.rootFolderPaths, [root.path])
        XCTAssertEqual(saved.openTabPaths, [file.path])
        XCTAssertEqual(saved.primaryTabPath, file.path)
    }

    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let recentStore: RecentFoldersStore
        let sessionFileURL: URL
        let sessionStore: WorkspaceSessionStore

        func folder(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.standardizedFileURL
        }

        func file(_ name: String, in folder: URL, content: String) throws -> URL {
            let url = folder.appendingPathComponent(name, isDirectory: false)
            try Data(content.utf8).write(to: url)
            return url.standardizedFileURL
        }

        @MainActor
        func makeModel(
            restoresPersistedRootsAtLaunch: Bool = true,
            sessionSaveDebounce: Duration = .milliseconds(10),
            errorPresenter: @escaping @MainActor (Error, String) -> Void = { _, _ in }
        ) -> WorkspaceModel {
            WorkspaceModel(
                restoresPersistedRootsAtLaunch: restoresPersistedRootsAtLaunch,
                recentFoldersStore: recentStore,
                workspaceSessionStore: sessionStore,
                sessionSaveDebounce: sessionSaveDebounce,
                errorPresenter: errorPresenter
            )
        }
    }

    private func makeFixture() throws -> Fixture {
        let directory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let suiteName = "WorkspaceSessionRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let sessionFileURL = directory.appendingPathComponent("session/workspace-session.json")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }
        return Fixture(
            directory: directory,
            defaults: defaults,
            recentStore: RecentFoldersStore(userDefaults: defaults),
            sessionFileURL: sessionFileURL,
            sessionStore: WorkspaceSessionStore(fileURL: sessionFileURL)
        )
    }
}
