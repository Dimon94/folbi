import AppKit
import XCTest
@testable import Folbi

@MainActor
final class DetailViewModeTests: XCTestCase {
    private let markdownURL = URL(fileURLWithPath: "/tmp/README.md")
    private let swiftURL = URL(fileURLWithPath: "/tmp/ContentView.swift")
    private let imageURL = URL(fileURLWithPath: "/tmp/diagram.png")
    private let pdfURL = URL(fileURLWithPath: "/tmp/spec.pdf")

    func testAvailableSegmentsAndTitlesCoverAllContentAndGitCombinations() {
        XCTAssertEqual(
            DetailViewSegment.available(content: .document(markdownURL), hasGitHistory: true),
            [.content, .markdownPreview, .gitHistory]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .document(markdownURL), hasGitHistory: true)
                .map { $0.title(documentURL: markdownURL) },
            ["编辑", "预览", "历史"]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: .document(markdownURL), hasGitHistory: false),
            [.content, .markdownPreview]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .document(markdownURL), hasGitHistory: false)
                .map { $0.title(documentURL: markdownURL) },
            ["编辑", "预览"]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: .document(swiftURL), hasGitHistory: true),
            [.content, .gitHistory]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .document(swiftURL), hasGitHistory: true)
                .map { $0.title(documentURL: swiftURL) },
            ["编辑", "历史"]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: .document(swiftURL), hasGitHistory: false),
            [.content]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: .image(imageURL), hasGitHistory: true),
            [.content, .gitHistory]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .image(imageURL), hasGitHistory: true)
                .map { $0.title(documentURL: nil) },
            ["文件", "历史"]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .image(imageURL), hasGitHistory: false),
            [.content]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: .readOnlyPreview(pdfURL, .pdf), hasGitHistory: true),
            [.content, .gitHistory]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .readOnlyPreview(pdfURL, .pdf), hasGitHistory: true)
                .map { $0.title(documentURL: nil) },
            ["文件", "历史"]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: .readOnlyPreview(pdfURL, .pdf), hasGitHistory: false),
            [.content]
        )

        XCTAssertEqual(
            DetailViewSegment.available(content: nil, hasGitHistory: true),
            [.content, .gitHistory]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: nil, hasGitHistory: true)
                .map { $0.title(documentURL: nil) },
            ["文件", "历史"]
        )
        XCTAssertEqual(
            DetailViewSegment.available(content: nil, hasGitHistory: false),
            [.content]
        )
    }

    func testSelectingSegmentsTransitionsMutuallyExclusivelyAndResignsFirstResponder() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("# Hello\n", path: "README.md", subject: "initial", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository))
        let content: WorkspaceContent = .document(markdownURL)
        var mode: DetailViewMode = .content
        var resignCount = 0

        XCTAssertTrue(mode.showsDocumentToolbarItems)
        XCTAssertFalse(mode.isShowingHistory)
        XCTAssertFalse(mode.isPreviewing(documentURL: markdownURL))

        mode.select(segment: .markdownPreview, content: content, gitHistory: history) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 1)
        XCTAssertTrue(mode.isPreviewing(documentURL: markdownURL))
        XCTAssertFalse(mode.isShowingHistory)
        XCTAssertTrue(mode.showsDocumentToolbarItems)
        XCTAssertEqual(mode.activeSegment(content: content, hasGitHistory: true), .markdownPreview)

        mode.select(segment: .markdownPreview, content: content, gitHistory: history) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 1)

        mode.select(segment: .gitHistory, content: content, gitHistory: history) {
            resignCount += 1
        }
        await history.waitForPendingTasks()
        XCTAssertEqual(resignCount, 2)
        XCTAssertTrue(mode.isShowingHistory)
        XCTAssertFalse(mode.isPreviewing(documentURL: markdownURL))
        XCTAssertFalse(mode.showsDocumentToolbarItems)
        XCTAssertTrue(mode.historyModel === history)
        XCTAssertEqual(history.commits.count, 1)
        XCTAssertEqual(mode.activeSegment(content: content, hasGitHistory: true), .gitHistory)

        mode.select(segment: .gitHistory, content: content, gitHistory: history) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 2)

        mode.select(segment: .content, content: content, gitHistory: history) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 2)
        XCTAssertFalse(mode.isShowingHistory)
        XCTAssertFalse(mode.isPreviewing(documentURL: markdownURL))
        XCTAssertTrue(mode.showsDocumentToolbarItems)
        XCTAssertEqual(mode.activeSegment(content: content, hasGitHistory: true), .content)
    }

    func testSelectingUnavailableSegmentsIsNoOp() {
        var mode: DetailViewMode = .content
        var resignCount = 0

        mode.select(segment: .markdownPreview, content: .document(swiftURL), gitHistory: nil) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 0)
        XCTAssertEqual(mode.activeSegment(content: .document(swiftURL), hasGitHistory: false), .content)

        mode.select(segment: .markdownPreview, content: .image(imageURL), gitHistory: nil) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 0)
        XCTAssertEqual(mode.activeSegment(content: .image(imageURL), hasGitHistory: false), .content)

        mode.select(segment: .gitHistory, content: .document(markdownURL), gitHistory: nil) {
            resignCount += 1
        }
        XCTAssertEqual(resignCount, 0)
        XCTAssertFalse(mode.isShowingHistory)
    }

    func testToggleMarkdownPreviewSwitchesBetweenContentPreviewAndFromHistory() throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("# Hello\n", path: "README.md", subject: "initial", in: repository)
        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository))

        let markdownContent: WorkspaceContent = .document(markdownURL)
        var mode: DetailViewMode = .content
        var resignCount = 0

        mode.toggleMarkdownPreview(content: markdownContent) { resignCount += 1 }
        XCTAssertEqual(resignCount, 1)
        XCTAssertTrue(mode.isPreviewing(documentURL: markdownURL))

        mode.toggleMarkdownPreview(content: markdownContent) { resignCount += 1 }
        XCTAssertEqual(resignCount, 1)
        XCTAssertEqual(mode.activeSegment(content: markdownContent, hasGitHistory: true), .content)

        mode = .gitHistory(history)
        mode.toggleMarkdownPreview(content: markdownContent) { resignCount += 1 }
        XCTAssertEqual(resignCount, 2)
        XCTAssertTrue(mode.isPreviewing(documentURL: markdownURL))
        XCTAssertFalse(mode.isShowingHistory)

        mode = .content
        mode.toggleMarkdownPreview(content: .document(swiftURL)) { resignCount += 1 }
        XCTAssertEqual(resignCount, 2)
        XCTAssertFalse(mode.isPreviewing(documentURL: swiftURL))
    }

    func testActiveSegmentClampsWhenContextNoLongerMatchesMode() throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("a\n", path: "a.txt", subject: "initial", in: repository)
        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository))

        let previewMode: DetailViewMode = .markdownPreview(markdownURL)
        XCTAssertEqual(previewMode.activeSegment(content: .document(swiftURL), hasGitHistory: true), .content)
        XCTAssertEqual(previewMode.activeSegment(content: nil, hasGitHistory: true), .content)

        let historyMode: DetailViewMode = .gitHistory(history)
        XCTAssertEqual(historyMode.activeSegment(content: .document(markdownURL), hasGitHistory: false), .content)
    }

    func testClickingAlreadySelectedFileInFolderTreeInvokesActivationCallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("folbi-detail-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("README.md")
        try "# Title\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let suiteName = "folbi-detail-mode-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(directory, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedFile = await model.openFile(at: fileURL)
        XCTAssertTrue(openedFile)

        var activations = 0
        let coordinator = FolderTreeView.Coordinator(model: model) {
            activations += 1
        }
        let outline = StubbedClickOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline
        coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: false
        )

        outline.stubbedClickedRow = 0
        coordinator.handleClick()
        XCTAssertEqual(activations, 0)

        outline.stubbedClickedRow = 1
        coordinator.handleClick()
        XCTAssertEqual(activations, 1)
    }
}

private final class StubbedClickOutlineView: NSOutlineView {
    var stubbedClickedRow = -1

    override var clickedRow: Int {
        stubbedClickedRow
    }
}
