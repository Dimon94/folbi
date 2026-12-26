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

    func testQuickOpenQueryParsesLineColumnAndInvalidSuffixes() {
        let sameFileLine = QuickOpenQuery.parse(":42")
        XCTAssertTrue(sameFileLine.isCurrentFileJump)
        XCTAssertEqual(sameFileLine.fileQuery, "")
        XCTAssertEqual(sameFileLine.targetLine, 42)
        XCTAssertNil(sameFileLine.targetColumn)
        XCTAssertFalse(sameFileLine.hasInvalidPositionSuffix)
        XCTAssertEqual(sameFileLine.positionBadge, ":42")

        let sameFileLineCol = QuickOpenQuery.parse(":42:10")
        XCTAssertTrue(sameFileLineCol.isCurrentFileJump)
        XCTAssertEqual(sameFileLineCol.targetLine, 42)
        XCTAssertEqual(sameFileLineCol.targetColumn, 10)
        XCTAssertFalse(sameFileLineCol.hasInvalidPositionSuffix)
        XCTAssertEqual(sameFileLineCol.positionBadge, ":42:10")

        let sameFilePromptOnly = QuickOpenQuery.parse(":")
        XCTAssertTrue(sameFilePromptOnly.isCurrentFileJump)
        XCTAssertNil(sameFilePromptOnly.targetLine)
        XCTAssertFalse(sameFilePromptOnly.hasInvalidPositionSuffix)

        let sameFileTrailingColon = QuickOpenQuery.parse(":42:")
        XCTAssertTrue(sameFileTrailingColon.isCurrentFileJump)
        XCTAssertEqual(sameFileTrailingColon.targetLine, 42)
        XCTAssertNil(sameFileTrailingColon.targetColumn)
        XCTAssertFalse(sameFileTrailingColon.hasInvalidPositionSuffix)

        let fileLine = QuickOpenQuery.parse("WorkspaceModel.swift:943")
        XCTAssertFalse(fileLine.isCurrentFileJump)
        XCTAssertEqual(fileLine.fileQuery, "WorkspaceModel.swift")
        XCTAssertEqual(fileLine.targetLine, 943)
        XCTAssertNil(fileLine.targetColumn)
        XCTAssertEqual(fileLine.positionBadge, ":943")

        let fileLineCol = QuickOpenQuery.parse("WorkspaceModel.swift:943:12")
        XCTAssertFalse(fileLineCol.isCurrentFileJump)
        XCTAssertEqual(fileLineCol.fileQuery, "WorkspaceModel.swift")
        XCTAssertEqual(fileLineCol.targetLine, 943)
        XCTAssertEqual(fileLineCol.targetColumn, 12)
        XCTAssertEqual(fileLineCol.positionBadge, ":943:12")

        let fileLineColTrailing = QuickOpenQuery.parse("Folbi/ContentView.swift:804:5:")
        XCTAssertEqual(fileLineColTrailing.fileQuery, "Folbi/ContentView.swift")
        XCTAssertEqual(fileLineColTrailing.targetLine, 804)
        XCTAssertEqual(fileLineColTrailing.targetColumn, 5)

        for invalidCurrent in [":0", ":-5", ":abc", ":42:0", ":42:abc", ":1:2:3"] {
            let parsed = QuickOpenQuery.parse(invalidCurrent)
            XCTAssertTrue(parsed.isCurrentFileJump, invalidCurrent)
            XCTAssertNil(parsed.targetLine, invalidCurrent)
            XCTAssertNil(parsed.targetColumn, invalidCurrent)
            XCTAssertTrue(parsed.hasInvalidPositionSuffix, invalidCurrent)
        }

        for invalidCrossFile in ["WorkspaceModel.swift:abc", "WorkspaceModel.swift:0", "WorkspaceModel.swift:-3", "WorkspaceModel.swift:42:abc"] {
            let parsed = QuickOpenQuery.parse(invalidCrossFile)
            XCTAssertFalse(parsed.isCurrentFileJump, invalidCrossFile)
            XCTAssertEqual(parsed.fileQuery, invalidCrossFile)
            XCTAssertNil(parsed.targetLine, invalidCrossFile)
            XCTAssertNil(parsed.targetColumn, invalidCrossFile)
        }
    }

    func testQuickOpenMatcherStripsLineColumnSuffixAndSkipsSameFileJump() {
        let root = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let workspace = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Folbi/WorkspaceModel.swift"),
            rootURL: root,
            relativePath: "Folbi/WorkspaceModel.swift",
            fileSize: 200
        )
        let tests = IndexedWorkspaceFile(
            url: root.appendingPathComponent("FolbiTests/WorkspaceModelTests.swift"),
            rootURL: root,
            relativePath: "FolbiTests/WorkspaceModelTests.swift",
            fileSize: 180
        )

        let crossFileResults = QuickOpenMatcher.rank(
            query: "WorkspaceModel.swift:943:12",
            files: [tests, workspace]
        )
        XCTAssertEqual(crossFileResults.first?.file, workspace)

        let sameFileResults = QuickOpenMatcher.rank(
            query: ":42:10",
            files: [tests, workspace]
        )
        XCTAssertTrue(sameFileResults.isEmpty)
    }

    func testDocumentLinePreviewClampsOutOfRangeLinesAndColumns() {
        let text = "first line\r\n    let value = 42\nthird"

        let exact = DocumentLinePreview.resolve(in: text, requestedLine: 2, requestedColumn: 5)
        XCTAssertEqual(exact.totalLines, 3)
        XCTAssertEqual(exact.clampedLine, 2)
        XCTAssertEqual(exact.clampedColumn, 5)
        XCTAssertEqual(exact.linePreview, "let value = 42")
        XCTAssertFalse(exact.wasLineClamped)
        XCTAssertEqual(exact.badgeText, ":2:5")

        let clamped = DocumentLinePreview.resolve(in: text, requestedLine: 999, requestedColumn: 999)
        XCTAssertEqual(clamped.totalLines, 3)
        XCTAssertEqual(clamped.clampedLine, 3)
        XCTAssertEqual(clamped.clampedColumn, 6)
        XCTAssertEqual(clamped.linePreview, "third")
        XCTAssertTrue(clamped.wasLineClamped)

        let empty = DocumentLinePreview.resolve(in: "", requestedLine: 5, requestedColumn: 3)
        XCTAssertEqual(empty.totalLines, 1)
        XCTAssertEqual(empty.clampedLine, 1)
        XCTAssertEqual(empty.clampedColumn, 1)
        XCTAssertEqual(empty.linePreview, "")
    }

    func testIncrementalLineIndexTracksAndInvalidatesAcrossEdits() {
        var index = IncrementalLineIndex()
        let initial: NSString = "alpha\r\nbeta\ngamma"

        let p0 = index.lineAndColumn(forUTF16Offset: 0, in: initial)
        XCTAssertEqual(p0.line, 1)
        XCTAssertEqual(p0.column, 1)

        let p2 = index.lineAndColumn(forUTF16Offset: 7, in: initial)
        XCTAssertEqual(p2.line, 2)
        XCTAssertEqual(p2.column, 1)

        let p3 = index.lineAndColumn(forUTF16Offset: 14, in: initial)
        XCTAssertEqual(p3.line, 3)
        XCTAssertEqual(p3.column, 3)

        index.invalidate(fromUTF16Offset: 7)
        let edited: NSString = "alpha\r\nb1\nb2\ngamma"
        let afterEdit = index.lineAndColumn(forUTF16Offset: 13, in: edited)
        XCTAssertEqual(afterEdit.line, 4)
        XCTAssertEqual(afterEdit.column, 1)

        let clamped = index.lineAndColumn(forUTF16Offset: 999, in: edited)
        XCTAssertEqual(clamped.line, 4)
        XCTAssertEqual(clamped.column, 6)
    }

    func testEditorCursorStateFormatsStatusTextAndAccessibilityLabel() {
        let collapsed = EditorCursorState(line: 42, column: 12, selectionLength: 0)
        XCTAssertEqual(collapsed.statusText, "行 42, 列 12")
        XCTAssertEqual(collapsed.accessibilityLabel, "第 42 行，第 12 列，点击转到行")

        let selected = EditorCursorState(line: 42, column: 12, selectionLength: 18)
        XCTAssertEqual(selected.statusText, "行 42, 列 12（已选 18）")
        XCTAssertEqual(selected.accessibilityLabel, "第 42 行，第 12 列，已选 18 个字符，点击转到行")
    }

    func testNavigateActiveDocumentTargetsFocusedSplitPane() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.swift")
        let fileB = root.appendingPathComponent("b.swift")
        try Data("a1\na2\na3\n".utf8).write(to: fileA)
        try Data("b1\nb2\nb3\n".utf8).write(to: fileB)

        let model = try makeIsolatedModel()
        _ = await model.openRootFolder(root, presentsError: false)
        _ = await model.openFile(at: fileA, presentsError: false)
        _ = await model.openFile(at: fileB, presentsError: false)
        model.toggleSplitPane()
        model.focusPane(.secondary)

        let targetURL = try XCTUnwrap(model.activeTab?.documentURL)
        let jumped = model.navigateActiveDocument(toLine: 2, column: 3)
        XCTAssertTrue(jumped)
        XCTAssertEqual(model.pendingEditorNavigation?.fileURL, targetURL.standardizedFileURL)
        XCTAssertEqual(model.pendingEditorNavigation?.line, 2)
        XCTAssertEqual(model.pendingEditorNavigation?.column, 3)
        XCTAssertEqual(model.pendingEditorNavigation?.length, 0)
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
