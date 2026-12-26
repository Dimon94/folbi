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

    func testIndexExcludesGitignoreAndDefaultBuildDirectoriesAndRespectsToggle() async throws {
        let root = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourcesDir = root.appendingPathComponent("Sources", isDirectory: true)
        let nodeModulesDir = root.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let swiftBuildDir = root.appendingPathComponent(".build/debug", isDirectory: true)
        let generatedDir = root.appendingPathComponent("generated", isDirectory: true)
        for directory in [sourcesDir, nodeModulesDir, swiftBuildDir, generatedDir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try Data("generated/\n*.log\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("struct Main {}\n".utf8).write(to: sourcesDir.appendingPathComponent("Main.swift"))
        try Data("export const x = 1\n".utf8).write(to: nodeModulesDir.appendingPathComponent("index.js"))
        try Data("binary\n".utf8).write(to: swiftBuildDir.appendingPathComponent("app.txt"))
        try Data("let generated = true\n".utf8).write(to: generatedDir.appendingPathComponent("Out.swift"))
        try Data("trace\n".utf8).write(to: root.appendingPathComponent("debug.log"))

        let model = try makeIsolatedModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        await model.waitForFileIndexIdle()

        XCTAssertEqual(model.indexedFiles.map(\.relativePath), [".gitignore", "Sources/Main.swift"])

        model.includeIgnoredFiles = true
        await model.waitForFileIndexIdle()
        let withIgnored = Set(model.indexedFiles.map(\.relativePath))
        XCTAssertTrue(withIgnored.contains("Sources/Main.swift"))
        XCTAssertTrue(withIgnored.contains("node_modules/pkg/index.js"))
        XCTAssertTrue(withIgnored.contains(".build/debug/app.txt"))
        XCTAssertTrue(withIgnored.contains("generated/Out.swift"))
        XCTAssertTrue(withIgnored.contains("debug.log"))
        XCTAssertFalse(withIgnored.contains(where: { $0.hasPrefix(".git/") }))

        model.includeIgnoredFiles = false
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), [".gitignore", "Sources/Main.swift"])
    }

    func testNonGitFolderFallsBackToDefaultBuildExclusions() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let nodeModules = root.appendingPathComponent("node_modules", isDirectory: true)
        let distDir = root.appendingPathComponent("dist", isDirectory: true)
        let venvDir = root.appendingPathComponent(".venv", isDirectory: true)
        let derivedDir = root.appendingPathComponent("DerivedData", isDirectory: true)
        for directory in [srcDir, nodeModules, distDir, venvDir, derivedDir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try Data("let app = 1\n".utf8).write(to: srcDir.appendingPathComponent("app.swift"))
        try Data("module.exports = {}\n".utf8).write(to: nodeModules.appendingPathComponent("dep.js"))
        try Data("bundle\n".utf8).write(to: distDir.appendingPathComponent("bundle.js"))
        try Data("print(1)\n".utf8).write(to: venvDir.appendingPathComponent("site.py"))
        try Data("derived\n".utf8).write(to: derivedDir.appendingPathComponent("info.txt"))

        let indexActor = WorkspaceFileIndexActor()
        let indexed = try await indexActor.rebuild(roots: [root])
        XCTAssertEqual(indexed.map(\.relativePath), ["src/app.swift"])
    }

    func testFSEventsFilteringSkipsExcludedAndGitignoredDirectories() async throws {
        let root = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("ignored_dir/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("let a = 1\n".utf8).write(to: srcDir.appendingPathComponent("A.swift"))

        let model = try makeIsolatedModel()
        _ = await model.openRootFolder(root, presentsError: false)
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), [".gitignore", "Sources/A.swift"])

        let nodeModulesDir = root.appendingPathComponent("node_modules", isDirectory: true)
        let ignoredDir = root.appendingPathComponent("ignored_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeModulesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
        try Data("dep\n".utf8).write(to: nodeModulesDir.appendingPathComponent("dep.js"))
        try Data("ignored\n".utf8).write(to: ignoredDir.appendingPathComponent("skip.swift"))
        try Data("let b = 2\n".utf8).write(to: srcDir.appendingPathComponent("B.swift"))

        model.handleFileSystemChange(
            .directories([
                nodeModulesDir.path: .subtree,
                ignoredDir.path: .subtree,
                srcDir.path: .children
            ]),
            watchedURLs: [root]
        )
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), [".gitignore", "Sources/A.swift", "Sources/B.swift"])
    }

    func testIndexEnforcesSafeFileCountCap() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        for index in 0..<8 {
            try Data("file \(index)\n".utf8).write(to: root.appendingPathComponent("file\(index).txt"))
        }

        let indexActor = WorkspaceFileIndexActor(maxIndexedFiles: 3)
        let snapshot = try await indexActor.rebuildSnapshot(roots: [root])
        XCTAssertEqual(snapshot.files.count, 3)
        XCTAssertTrue(snapshot.isCapped)

        let model = try makeIsolatedModel(fileIndexMaxFiles: 3)
        _ = await model.openRootFolder(root, presentsError: false)
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.count, 3)
        XCTAssertTrue(model.isFileIndexCapped)
    }

    func testStructuralEqualityIgnoresFileSizeAndSeparatesRevisions() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Note.swift")
        let small = IndexedWorkspaceFile(url: fileURL, rootURL: root, relativePath: "Note.swift", fileSize: 10)
        let large = IndexedWorkspaceFile(url: fileURL, rootURL: root, relativePath: "Note.swift", fileSize: 250)
        XCTAssertEqual(small, large)
        XCTAssertEqual(small.hashValue, large.hashValue)

        try Data("let v = 1\n".utf8).write(to: fileURL)
        let model = try makeIsolatedModel()
        _ = await model.openRootFolder(root, presentsError: false)
        await model.waitForFileIndexIdle()

        let initialStructureRev = model.fileIndexStructureRevision
        let initialContentRev = model.fileIndexContentRevision

        try Data("let v = 1234567890\n".utf8).write(to: fileURL)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()

        XCTAssertEqual(model.fileIndexStructureRevision, initialStructureRev)
        XCTAssertGreaterThan(model.fileIndexContentRevision, initialContentRev)
        XCTAssertEqual(model.indexedFiles.first?.fileSize, "let v = 1234567890\n".utf8.count)
    }

    func testQuickOpenStateRanksOffMainActorCancelsSupersededAndPreservesPreviousResults() async throws {
        let root = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let alpha = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Alpha.swift"),
            rootURL: root,
            relativePath: "Alpha.swift",
            fileSize: 100
        )
        let beta = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Beta.swift"),
            rootURL: root,
            relativePath: "Beta.swift",
            fileSize: 100
        )
        let files = [alpha, beta]

        actor RankRecorder {
            var observedMainThreadValues: [Bool] = []
            var cancelledQueries: [String] = []

            func recordMainThread(_ isMain: Bool) {
                observedMainThreadValues.append(isMain)
            }

            func recordCancelled(_ query: String) {
                cancelledQueries.append(query)
            }
        }

        let recorder = RankRecorder()
        let state = QuickOpenState { query, files, recentFileURLs, multiRoot, limit in
            await recorder.recordMainThread(QuickOpenAndIndexTests.checkIsMainThread())
            if query == "slow" {
                do {
                    try await Task.sleep(for: .milliseconds(150))
                } catch {
                    await recorder.recordCancelled(query)
                    return []
                }
            }
            return QuickOpenMatcher.rank(
                query: query,
                files: files,
                recentFileURLs: recentFileURLs,
                multiRoot: multiRoot,
                limit: limit
            )
        }

        state.scheduleRanking(query: "Alpha", files: files, recentFileURLs: [], multiRoot: false)
        await state.waitForRankingIdle()
        XCTAssertEqual(state.results.map(\.file), [alpha])
        XCTAssertFalse(state.isRanking)

        state.scheduleRanking(query: "slow", files: files, recentFileURLs: [], multiRoot: false)
        XCTAssertTrue(state.isRanking)
        XCTAssertEqual(state.results.map(\.file), [alpha])

        try await Task.sleep(for: .milliseconds(20))
        state.scheduleRanking(query: "Beta", files: files, recentFileURLs: [], multiRoot: false)
        await state.waitForRankingIdle()

        XCTAssertEqual(state.results.map(\.file), [beta])
        XCTAssertFalse(state.isRanking)

        let mainThreadFlags = await recorder.observedMainThreadValues
        XCTAssertFalse(mainThreadFlags.isEmpty)
        XCTAssertTrue(mainThreadFlags.allSatisfy { !$0 })
        let cancelled = await recorder.cancelledQueries
        XCTAssertEqual(cancelled, ["slow"])
    }

    private nonisolated static func checkIsMainThread() -> Bool {
        Thread.isMainThread
    }

    private func makeIsolatedModel(
        fileIndexDelay: Duration? = nil,
        fileIndexMaxFiles: Int = WorkspaceFileIndexActor.defaultMaxIndexedFiles,
        abandonDocumentPrompt: (@MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision)? = nil
    ) throws -> WorkspaceModel {
        let suiteName = "FolbiTests.QuickOpen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            fileIndexDelay: fileIndexDelay,
            fileIndexMaxFiles: fileIndexMaxFiles,
            abandonDocumentPrompt: abandonDocumentPrompt ?? { _, _ in .discard }
        )
    }
}
