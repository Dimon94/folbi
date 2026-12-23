import Foundation
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class ProjectSearchTests: XCTestCase {
    func testProjectSearchSupportsCaseWholeWordRegexAndGlobFilters() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourcesDir = root.appendingPathComponent("Sources", isDirectory: true)
        let testsDir = root.appendingPathComponent("Tests", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcesDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: testsDir, withIntermediateDirectories: false)

        let mainFile = sourcesDir.appendingPathComponent("Main.swift")
        let helperFile = sourcesDir.appendingPathComponent("Helper.txt")
        let testFile = testsDir.appendingPathComponent("MainTests.swift")

        try Data("let token = 1\nlet TokenValue = 2\nlet TOKEN = 3\n".utf8).write(to: mainFile)
        try Data("token in text file\n".utf8).write(to: helperFile)
        try Data("func testToken() { let token = 4 }\n".utf8).write(to: testFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor()

        let caseSensitive = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "Token", isCaseSensitive: true),
            files: files
        )
        XCTAssertEqual(caseSensitive.groups.flatMap(\.matches).count, 2)

        let wholeWord = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "token", isCaseSensitive: true, isWholeWord: true),
            files: files
        )
        XCTAssertEqual(wholeWord.groups.flatMap(\.matches).count, 3)

        let regexMatches = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "let\\s+\\w+\\s*=\\s*[0-9]+", isRegularExpression: true),
            files: files
        )
        XCTAssertEqual(regexMatches.groups.flatMap(\.matches).count, 4)

        let filtered = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(
                text: "token",
                includeGlob: "*.swift",
                excludeGlob: "Tests/**"
            ),
            files: files
        )
        XCTAssertEqual(filtered.groups.map(\.file.relativePath), ["Sources/Main.swift"])

        let invalidRegex = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "[unclosed", isRegularExpression: true),
            files: files
        )
        XCTAssertNotNil(invalidRegex.regexError)
    }

    func testProjectSearchSkipsBinaryNonUTF8AndOversizedFiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let validFile = root.appendingPathComponent("valid.txt")
        let binaryFile = root.appendingPathComponent("binary.dat")
        let nonUTF8File = root.appendingPathComponent("latin1.txt")
        let largeFile = root.appendingPathComponent("large.txt")

        try Data("needle here\n".utf8).write(to: validFile)
        try Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x00, 0x01]).write(to: binaryFile)
        try Data([0xFF, 0xFE, 0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65]).write(to: nonUTF8File)
        try Data(String(repeating: "needle\n", count: 400).utf8).write(to: largeFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor(maxDocumentBytes: 1_024)

        let outcome = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "needle"),
            files: files
        )

        XCTAssertEqual(outcome.groups.map(\.file.relativePath), ["valid.txt"])
        XCTAssertEqual(outcome.totalMatches, 1)
    }

    func testProjectSearchRespectsMaxMatchesTruncationAndCancellation() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.txt")
        let fileB = root.appendingPathComponent("b.txt")
        try Data(Array(repeating: "match line", count: 20).joined(separator: "\n").utf8).write(to: fileA)
        try Data(Array(repeating: "match line", count: 20).joined(separator: "\n").utf8).write(to: fileB)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])

        let cappedActor = ProjectSearchActor()
        let cappedOutcome = await collectSearch(
            actor: cappedActor,
            query: ProjectSearchQuery(text: "match", maxMatches: 10),
            files: files
        )
        XCTAssertEqual(cappedOutcome.totalMatches, 10)
        XCTAssertTrue(cappedOutcome.truncated)

        let slowActor = ProjectSearchActor(testDelay: .milliseconds(80))
        let state = ProjectSearchState(searchActor: slowActor)
        state.queryText = "match"
        state.runSearch(files: files, debounce: nil)
        state.queryText = "nonexistent-term"
        state.runSearch(files: files, debounce: nil)
        await state.waitForSearchIdle()

        XCTAssertFalse(state.isSearching)
        XCTAssertEqual(state.totalMatches, 0)
        XCTAssertTrue(state.groups.isEmpty)
    }

    func testEditorNavigationTargetComputesClampedUTF16Range() {
        let url = URL(fileURLWithPath: "/tmp/sample.swift")
        let text = "line1\r\nhello world\nthird"

        let target = EditorNavigationTarget(fileURL: url, line: 2, column: 7, length: 5)
        let range = target.utf16Range(in: text)
        XCTAssertEqual((text as NSString).substring(with: range), "world")

        let clampedTarget = EditorNavigationTarget(fileURL: url, line: 99, column: 99, length: 10)
        let clampedRange = clampedTarget.utf16Range(in: text)
        XCTAssertEqual(clampedRange.location, (text as NSString).length)
        XCTAssertEqual(clampedRange.length, 0)
    }

    func testProjectSearchKeyboardNavigatorMovesCollapsesAndExpandsGroups() {
        let root = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let fileA = IndexedWorkspaceFile(
            url: root.appendingPathComponent("A.swift"),
            rootURL: root,
            relativePath: "A.swift",
            fileSize: 64
        )
        let fileB = IndexedWorkspaceFile(
            url: root.appendingPathComponent("B.swift"),
            rootURL: root,
            relativePath: "B.swift",
            fileSize: 64
        )
        let matchA1 = ProjectSearchLineMatch(
            id: "a1",
            fileURL: fileA.url,
            lineNumber: 10,
            column: 5,
            matchUTF16Length: 6,
            lineText: "let symbol = 1",
            matchUTF16LocationInSnippet: 4,
            matchUTF16LengthInSnippet: 6
        )
        let matchB1 = ProjectSearchLineMatch(
            id: "b1",
            fileURL: fileB.url,
            lineNumber: 20,
            column: 5,
            matchUTF16Length: 6,
            lineText: "let symbol = 2",
            matchUTF16LocationInSnippet: 4,
            matchUTF16LengthInSnippet: 6
        )
        let groups = [
            ProjectSearchFileGroup(file: fileA, matches: [matchA1]),
            ProjectSearchFileGroup(file: fileB, matches: [matchB1])
        ]

        let allItems = ProjectSearchKeyboardNavigator.visibleItems(groups: groups, collapsedFileURLs: [])
        XCTAssertEqual(allItems, [.fileGroup(fileA.url), .match(matchA1), .fileGroup(fileB.url), .match(matchB1)])

        let first = ProjectSearchKeyboardNavigator.moveSelection(current: nil, delta: 1, items: allItems)
        XCTAssertEqual(first, .fileGroup(fileA.url))

        let second = ProjectSearchKeyboardNavigator.moveSelection(current: first, delta: 1, items: allItems)
        XCTAssertEqual(second, .match(matchA1))

        let leftFromMatch = ProjectSearchKeyboardNavigator.handleLeftArrow(current: second, collapsedFileURLs: [])
        XCTAssertEqual(leftFromMatch.selected, .fileGroup(fileA.url))
        XCTAssertTrue(leftFromMatch.collapsedFileURLs.isEmpty)

        let leftFromGroup = ProjectSearchKeyboardNavigator.handleLeftArrow(
            current: leftFromMatch.selected,
            collapsedFileURLs: leftFromMatch.collapsedFileURLs
        )
        XCTAssertEqual(leftFromGroup.selected, .fileGroup(fileA.url))
        XCTAssertTrue(leftFromGroup.collapsedFileURLs.contains(fileA.url))

        let collapsedItems = ProjectSearchKeyboardNavigator.visibleItems(
            groups: groups,
            collapsedFileURLs: leftFromGroup.collapsedFileURLs
        )
        XCTAssertEqual(collapsedItems, [.fileGroup(fileA.url), .fileGroup(fileB.url), .match(matchB1)])

        let rightToExpand = ProjectSearchKeyboardNavigator.handleRightArrow(
            current: .fileGroup(fileA.url),
            groups: groups,
            collapsedFileURLs: leftFromGroup.collapsedFileURLs
        )
        XCTAssertEqual(rightToExpand.selected, .fileGroup(fileA.url))
        XCTAssertFalse(rightToExpand.collapsedFileURLs.contains(fileA.url))

        let rightIntoMatch = ProjectSearchKeyboardNavigator.handleRightArrow(
            current: rightToExpand.selected,
            groups: groups,
            collapsedFileURLs: rightToExpand.collapsedFileURLs
        )
        XCTAssertEqual(rightIntoMatch.selected, .match(matchA1))
    }

    func testProjectSearchEmptyStateDistinguishesIndexingHiddenFiltersAndNoMatches() {
        XCTAssertEqual(
            ProjectSearchEmptyState.resolve(isIndexingFiles: true, activeFilterCount: 1, showsFilterFields: false),
            .indexing
        )
        XCTAssertEqual(
            ProjectSearchEmptyState.resolve(isIndexingFiles: false, activeFilterCount: 2, showsFilterFields: false),
            .filteredEmpty(activeFilterCount: 2, filtersHidden: true)
        )
        XCTAssertEqual(
            ProjectSearchEmptyState.resolve(isIndexingFiles: false, activeFilterCount: 1, showsFilterFields: true),
            .filteredEmpty(activeFilterCount: 1, filtersHidden: false)
        )
        XCTAssertEqual(
            ProjectSearchEmptyState.resolve(isIndexingFiles: false, activeFilterCount: 0, showsFilterFields: false),
            .noMatches
        )
    }

    func testDiscoveryFocusStateRevealsCollapsedSidebarAndTogglesQuickOpen() {
        var focusState = DiscoveryFocusState(
            columnVisibility: .detailOnly,
            sidebarMode: .files,
            isQuickOpenPresented: true,
            projectSearchFocusTrigger: 0
        )

        focusState.revealProjectSearch()
        XCTAssertEqual(focusState.columnVisibility, .all)
        XCTAssertEqual(focusState.sidebarMode, .search)
        XCTAssertFalse(focusState.isQuickOpenPresented)
        XCTAssertEqual(focusState.projectSearchFocusTrigger, 1)

        XCTAssertTrue(focusState.toggleQuickOpen())
        XCTAssertTrue(focusState.isQuickOpenPresented)
        XCTAssertFalse(focusState.toggleQuickOpen())
        XCTAssertFalse(focusState.isQuickOpenPresented)
    }

    private struct SearchOutcome {
        var groups: [ProjectSearchFileGroup] = []
        var totalMatches = 0
        var truncated = false
        var regexError: String?
    }

    private func collectSearch(
        actor: ProjectSearchActor,
        query: ProjectSearchQuery,
        files: [IndexedWorkspaceFile]
    ) async -> SearchOutcome {
        var outcome = SearchOutcome()
        let stream = await actor.search(query: query, files: files)
        for await event in stream {
            switch event {
            case .fileMatches(let group):
                outcome.groups.append(group)
            case .completed(let total, _, let truncated):
                outcome.totalMatches = total
                outcome.truncated = truncated
            case .invalidRegularExpression(let message):
                outcome.regexError = message
            }
        }
        return outcome
    }
}
