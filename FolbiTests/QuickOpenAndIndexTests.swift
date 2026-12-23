import Foundation
import XCTest
@testable import Folbi

@MainActor
final class QuickOpenAndIndexTests: XCTestCase {
    func testFuzzyScoringRanksExactPrefixBoundaryAndRecency() throws {
        let root = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let exact = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/Editor.swift"),
            rootURL: root,
            relativePath: "Sources/Editor.swift",
            fileSize: 120
        )
        let prefix = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/EditorPane.swift"),
            rootURL: root,
            relativePath: "Sources/EditorPane.swift",
            fileSize: 120
        )
        let subsequence = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/ExtendedDirectoryOrder.swift"),
            rootURL: root,
            relativePath: "Sources/ExtendedDirectoryOrder.swift",
            fileSize: 120
        )
        let unrelated = IndexedWorkspaceFile(
            url: root.appendingPathComponent("README.md"),
            rootURL: root,
            relativePath: "README.md",
            fileSize: 80
        )

        let results = QuickOpenMatcher.rank(
            query: "Editor.swift",
            files: [unrelated, subsequence, prefix, exact]
        )

        XCTAssertEqual(results.first?.file, exact)
        XCTAssertFalse(results.contains(where: { $0.file == unrelated }))

        let emptyQueryWithRecency = QuickOpenMatcher.rank(
            query: "",
            files: [exact, prefix, subsequence, unrelated],
            recentFileURLs: [unrelated.url, prefix.url]
        )
        XCTAssertEqual(emptyQueryWithRecency.prefix(2).map(\.file), [unrelated, prefix])

        let fuzzyWithRecency = QuickOpenMatcher.rank(
            query: "edp",
            files: [exact, prefix, subsequence],
            recentFileURLs: [prefix.url]
        )
        XCTAssertEqual(fuzzyWithRecency.first?.file, prefix)
    }

    func testIndexSkipsSymlinkLoopsAndGitDirectoryWhileKeepingDotfiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        let githubDir = root.appendingPathComponent(".github", isDirectory: true)
        let nestedDir = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: githubDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: false)

        try Data("ref: refs/heads/main\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
        try Data("*.xcuserstate\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("name: CI\n".utf8).write(to: githubDir.appendingPathComponent("ci.yml"))
        try Data("struct App {}\n".utf8).write(to: nestedDir.appendingPathComponent("App.swift"))

        try FileManager.default.createSymbolicLink(
            at: nestedDir.appendingPathComponent("loopBack"),
            withDestinationURL: root
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("linkedFile.swift"),
            withDestinationURL: nestedDir.appendingPathComponent("App.swift")
        )

        let indexActor = WorkspaceFileIndexActor()
        let indexed = try await indexActor.rebuild(roots: [root])
        let relativePaths = indexed.map(\.relativePath)

        XCTAssertEqual(relativePaths, [".github/ci.yml", ".gitignore", "Sources/App.swift"])
    }

    func testIncrementalFSEventsUpdateIndexOnCreateRenameAndTrash() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: false)
        let alpha = src.appendingPathComponent("alpha.swift")
        try Data("let alpha = 1\n".utf8).write(to: alpha)

        let model = try makeIsolatedModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift"])

        let beta = src.appendingPathComponent("beta.swift")
        try Data("let beta = 2\n".utf8).write(to: beta)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift", "src/beta.swift"])

        let gamma = src.appendingPathComponent("gamma.swift")
        try FileManager.default.moveItem(at: beta, to: gamma)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift", "src/gamma.swift"])

        try FileManager.default.removeItem(at: alpha)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/gamma.swift"])
    }

    func testRootGenerationCancelsStaleIndexBuild() async throws {
        let firstRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        let secondRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }

        try Data("first\n".utf8).write(to: firstRoot.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: secondRoot.appendingPathComponent("second.txt"))

        let model = try makeIsolatedModel(fileIndexDelay: .milliseconds(80))
        let openedFirst = await model.openRootFolder(firstRoot, presentsError: false)
        XCTAssertTrue(openedFirst)

        let openedSecond = await model.openRootFolder(secondRoot, presentsError: false)
        XCTAssertTrue(openedSecond)
        await model.waitForFileIndexIdle()

        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["second.txt"])
    }

    func testJumpingToFileOpensNewTabWithNavigationWhilePreservingDirtyTab() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.swift")
        let fileB = root.appendingPathComponent("b.swift")
        try Data("let a = 1\n".utf8).write(to: fileA)
        try Data("let b = 2\nlet target = 3\n".utf8).write(to: fileB)

        var promptCount = 0
        let model = try makeIsolatedModel(abandonDocumentPrompt: { _, _ in
            promptCount += 1
            return .cancel
        })

        _ = await model.openRootFolder(root, presentsError: false)
        let openedA = await model.openFile(at: fileA, presentsError: false)
        XCTAssertTrue(openedA)
        model.text = "let a = 999\n"
        XCTAssertTrue(model.isDirty)

        let jumped = await model.openFile(at: fileB, targetLine: 2, targetColumn: 5, targetLength: 6, presentsError: false)
        XCTAssertTrue(jumped)
        XCTAssertEqual(promptCount, 0)
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.documentURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.pendingEditorNavigation?.fileURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.pendingEditorNavigation?.line, 2)
        XCTAssertEqual(model.pendingEditorNavigation?.column, 5)
        XCTAssertEqual(model.pendingEditorNavigation?.length, 6)

        let tabA = try XCTUnwrap(model.tab(for: fileA))
        XCTAssertTrue(tabA.isDirty)
        XCTAssertEqual(tabA.text, "let a = 999\n")
    }

    func testOpenMissingFileReturnsFalseWithoutCrashing() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let model = try makeIsolatedModel()
        _ = await model.openRootFolder(root, presentsError: false)
        let missingFile = root.appendingPathComponent("does-not-exist.swift")

        let opened = await model.openFile(at: missingFile, presentsError: false)
        XCTAssertFalse(opened)
        XCTAssertNil(model.documentURL)
    }

    private func makeIsolatedModel(
        fileIndexDelay: Duration? = nil,
        abandonDocumentPrompt: (@MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision)? = nil
    ) throws -> WorkspaceModel {
        let suiteName = "FolbiTests.QuickOpen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            fileIndexDelay: fileIndexDelay,
            abandonDocumentPrompt: abandonDocumentPrompt ?? { _, _ in .discard }
        )
    }
}
