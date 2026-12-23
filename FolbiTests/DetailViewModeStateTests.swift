import XCTest
@testable import Folbi

@MainActor
final class DetailViewModeStateTests: XCTestCase {
    func testTogglePreviewTransitionsForMarkdownAndIgnoresNonMarkdown() {
        var state = DetailViewModeState()
        let markdownURL = URL(fileURLWithPath: "/tmp/README.md")
        let swiftURL = URL(fileURLWithPath: "/tmp/ContentView.swift")

        XCTAssertFalse(state.togglePreview(documentURL: nil))
        XCTAssertEqual(state.mode, .content)

        XCTAssertFalse(state.togglePreview(documentURL: swiftURL))
        XCTAssertEqual(state.mode, .content)

        XCTAssertTrue(state.togglePreview(documentURL: markdownURL))
        XCTAssertEqual(state.mode, .markdownPreview(markdownURL))
        XCTAssertTrue(state.isPreviewing(documentURL: markdownURL))
        XCTAssertFalse(state.isPreviewing(documentURL: URL(fileURLWithPath: "/tmp/OTHER.md")))
        XCTAssertFalse(state.isShowingHistory)

        XCTAssertFalse(state.togglePreview(documentURL: markdownURL))
        XCTAssertEqual(state.mode, .content)
        XCTAssertFalse(state.isPreviewing(documentURL: markdownURL))
    }

    func testToggleHistoryTransitionsFromContentAndMarkdownPreview() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)
        let markdownURL = repository.appendingPathComponent("README.md")

        var state = DetailViewModeState()

        XCTAssertNil(state.toggleHistory(gitHistory: nil))
        XCTAssertEqual(state.mode, .content)

        let entered = state.toggleHistory(gitHistory: history)
        XCTAssertTrue(entered === history)
        XCTAssertEqual(state.mode, .gitHistory(history))
        XCTAssertTrue(state.isShowingHistory)
        XCTAssertTrue(state.historyModel === history)

        XCTAssertNil(state.toggleHistory(gitHistory: history))
        XCTAssertEqual(state.mode, .content)
        XCTAssertFalse(state.isShowingHistory)
        XCTAssertNil(state.historyModel)

        XCTAssertTrue(state.togglePreview(documentURL: markdownURL))
        XCTAssertEqual(state.mode, .markdownPreview(markdownURL))

        let enteredFromPreview = state.toggleHistory(gitHistory: history)
        XCTAssertTrue(enteredFromPreview === history)
        XCTAssertEqual(state.mode, .gitHistory(history))
        XCTAssertFalse(state.isPreviewing(documentURL: markdownURL))
        XCTAssertTrue(state.isShowingHistory)
    }

    func testTogglePreviewFromGitHistoryTransitionsDirectlyToMarkdownPreview() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)
        let markdownURL = repository.appendingPathComponent("README.md")
        let swiftURL = repository.appendingPathComponent("App.swift")

        var state = DetailViewModeState()
        _ = state.toggleHistory(gitHistory: history)
        XCTAssertEqual(state.mode, .gitHistory(history))

        XCTAssertFalse(state.togglePreview(documentURL: swiftURL))
        XCTAssertEqual(state.mode, .gitHistory(history))

        XCTAssertTrue(state.togglePreview(documentURL: markdownURL))
        XCTAssertEqual(state.mode, .markdownPreview(markdownURL))
        XCTAssertTrue(state.isPreviewing(documentURL: markdownURL))
        XCTAssertFalse(state.isShowingHistory)
    }

    func testHandleContentChangeResetsGitHistoryAndPreviewForAllContentCases() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)

        let contents: [WorkspaceContent?] = [
            .document(repository.appendingPathComponent("note.txt")),
            .image(repository.appendingPathComponent("photo.png")),
            .readOnlyPreview(repository.appendingPathComponent("spec.pdf"), .pdf),
            nil
        ]

        for content in contents {
            var historyState = DetailViewModeState()
            _ = historyState.toggleHistory(gitHistory: history)
            historyState.handleContentChange(content)
            XCTAssertEqual(historyState.mode, .content)

            var previewState = DetailViewModeState()
            _ = previewState.togglePreview(documentURL: repository.appendingPathComponent("README.md"))
            previewState.handleContentChange(content)
            XCTAssertEqual(previewState.mode, .content)
        }
    }

    func testHandleGitHistoryChangeResetsOnlyWhenHistoryIdentityChanges() async throws {
        let firstRepo = try GitTestSupport.makeRepository()
        let secondRepo = try GitTestSupport.makeRepository()
        defer {
            try? FileManager.default.removeItem(at: firstRepo)
            try? FileManager.default.removeItem(at: secondRepo)
        }
        let rawFirstHistory = await GitHistoryModel(rootFolderURL: firstRepo)
        let rawSecondHistory = await GitHistoryModel(rootFolderURL: secondRepo)
        let firstHistory = try XCTUnwrap(rawFirstHistory)
        let secondHistory = try XCTUnwrap(rawSecondHistory)
        let markdownURL = firstRepo.appendingPathComponent("README.md")

        var state = DetailViewModeState()
        _ = state.toggleHistory(gitHistory: firstHistory)

        state.handleGitHistoryChange(firstHistory)
        XCTAssertEqual(state.mode, .gitHistory(firstHistory))

        state.handleGitHistoryChange(secondHistory)
        XCTAssertEqual(state.mode, .content)

        _ = state.toggleHistory(gitHistory: secondHistory)
        state.handleGitHistoryChange(nil)
        XCTAssertEqual(state.mode, .content)

        _ = state.togglePreview(documentURL: markdownURL)
        state.handleGitHistoryChange(secondHistory)
        XCTAssertEqual(state.mode, .markdownPreview(markdownURL))
    }

    func testExitHistoryExitsOnlyGitHistoryMode() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)
        let markdownURL = repository.appendingPathComponent("README.md")

        var state = DetailViewModeState()
        state.exitHistory()
        XCTAssertEqual(state.mode, .content)

        _ = state.togglePreview(documentURL: markdownURL)
        state.exitHistory()
        XCTAssertEqual(state.mode, .markdownPreview(markdownURL))

        _ = state.toggleHistory(gitHistory: history)
        state.exitHistory()
        XCTAssertEqual(state.mode, .content)
    }
}
