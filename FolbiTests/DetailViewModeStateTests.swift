import XCTest
@testable import Folbi

@MainActor
final class DetailViewModeStateTests: XCTestCase {
    func testToggleHistoryTransitionsBetweenContentAndGitHistory() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)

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
    }

    func testHandleContentChangeResetsGitHistoryForAllContentCases() async throws {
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

        var state = DetailViewModeState()
        _ = state.toggleHistory(gitHistory: firstHistory)

        state.handleGitHistoryChange(firstHistory)
        XCTAssertEqual(state.mode, .gitHistory(firstHistory))

        state.handleGitHistoryChange(secondHistory)
        XCTAssertEqual(state.mode, .content)

        _ = state.toggleHistory(gitHistory: secondHistory)
        state.handleGitHistoryChange(nil)
        XCTAssertEqual(state.mode, .content)
    }

    func testExitHistoryExitsGitHistoryMode() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let rawHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(rawHistory)

        var state = DetailViewModeState()
        state.exitHistory()
        XCTAssertEqual(state.mode, .content)

        _ = state.toggleHistory(gitHistory: history)
        state.exitHistory()
        XCTAssertEqual(state.mode, .content)
    }
}
