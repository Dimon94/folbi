import AppKit
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class UnsupportedSelectionNoticeTests: XCTestCase {
    func testOpeningUnsupportedFilesSetsNoticeAndPreservesActiveDocument() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let noteURL = root.appendingPathComponent("AGENTS.md")
        try "# AGENTS\n".write(to: noteURL, atomically: true, encoding: .utf8)

        let dsStoreURL = root.appendingPathComponent(".DS_Store")
        try Data([0x00, 0x00, 0x00, 0x01, 0xFF, 0xFE, 0x80]).write(to: dsStoreURL)

        let oversizedURL = root.appendingPathComponent("huge.log")
        try Data(repeating: 0x61, count: DocumentIO.maximumDocumentBytes + 1).write(to: oversizedURL)

        let missingURL = root.appendingPathComponent("missing.txt")

        let model = makeIsolatedModel()
        let openedNote = await model.openFile(at: noteURL)
        XCTAssertTrue(openedNote)
        let initialRevision = model.documentRevision
        XCTAssertNil(model.unsupportedSelectionNotice)

        let openedDSStore = await model.openFile(at: dsStoreURL)
        XCTAssertTrue(openedDSStore)
        XCTAssertEqual(model.currentContent, .document(noteURL.standardizedFileURL))
        XCTAssertEqual(model.documentURL, noteURL.standardizedFileURL)
        XCTAssertEqual(model.text, "# AGENTS\n")
        XCTAssertEqual(model.documentRevision, initialRevision)
        XCTAssertEqual(model.treeSelectionURL, dsStoreURL.standardizedFileURL)
        XCTAssertEqual(
            model.unsupportedSelectionNotice,
            UnsupportedSelectionNotice(
                url: dsStoreURL.standardizedFileURL,
                reason: FolbiError.notUTF8.localizedDescription
            )
        )
        XCTAssertEqual(model.unsupportedSelectionNotice?.fileName, ".DS_Store")

        let openedOversized = await model.openFile(at: oversizedURL)
        XCTAssertTrue(openedOversized)
        XCTAssertEqual(model.currentContent, .document(noteURL.standardizedFileURL))
        XCTAssertEqual(model.documentRevision, initialRevision)
        XCTAssertEqual(model.treeSelectionURL, oversizedURL.standardizedFileURL)
        XCTAssertEqual(
            model.unsupportedSelectionNotice,
            UnsupportedSelectionNotice(
                url: oversizedURL.standardizedFileURL,
                reason: FolbiError.fileTooLarge(maximumBytes: DocumentIO.maximumDocumentBytes).localizedDescription
            )
        )

        let openedMissing = await model.openFile(at: missingURL)
        XCTAssertTrue(openedMissing)
        XCTAssertEqual(model.currentContent, .document(noteURL.standardizedFileURL))
        XCTAssertEqual(model.documentRevision, initialRevision)
        XCTAssertEqual(model.treeSelectionURL, missingURL.standardizedFileURL)
        XCTAssertEqual(model.unsupportedSelectionNotice?.url, missingURL.standardizedFileURL)
        XCTAssertFalse(model.unsupportedSelectionNotice?.reason.isEmpty ?? true)
    }

    func testNoticeClearsOnSupportedDocumentReturnImagePreviewAndDismiss() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let noteA = root.appendingPathComponent("AGENTS.md")
        let noteB = root.appendingPathComponent("CLAUDE.md")
        let dsStore = root.appendingPathComponent(".DS_Store")
        let pdfURL = root.appendingPathComponent("reference.pdf")
        try "A".write(to: noteA, atomically: true, encoding: .utf8)
        try "B".write(to: noteB, atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE, 0x00]).write(to: dsStore)
        try Data("%PDF-1.4\n".utf8).write(to: pdfURL)

        let imageFixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/png-no-extension")

        let model = makeIsolatedModel()
        _ = await model.openFile(at: noteA)

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        _ = await model.openFile(at: noteA)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.treeSelectionURL, noteA.standardizedFileURL)

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        _ = await model.openFile(at: noteB)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.documentURL, noteB.standardizedFileURL)

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        _ = await model.openFile(at: imageFixture)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.currentContent, .image(imageFixture.standardizedFileURL))

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        _ = await model.openFile(at: imageFixture)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.treeSelectionURL, imageFixture.standardizedFileURL)

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        _ = await model.openFile(at: pdfURL)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.currentContent, .readOnlyPreview(pdfURL.standardizedFileURL, .pdf))

        _ = await model.openFile(at: dsStore)
        XCTAssertNotNil(model.unsupportedSelectionNotice)
        model.dismissUnsupportedSelectionNotice()
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.treeSelectionURL, dsStore.standardizedFileURL)
    }

    func testSidebarSelectionPreservesEditorClearsNoticeOnDirectoryAndDecouplesRightClick() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let folderURL = root.appendingPathComponent("10-Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        let dsStoreURL = root.appendingPathComponent(".DS_Store")
        try Data([0x00, 0x01, 0xFF, 0xFE]).write(to: dsStoreURL)
        let agentsURL = root.appendingPathComponent("AGENTS.md")
        try "# AGENTS.md\n".write(to: agentsURL, atomically: true, encoding: .utf8)
        let claudeURL = root.appendingPathComponent("CLAUDE.md")
        try "# CLAUDE.md\n".write(to: claudeURL, atomically: true, encoding: .utf8)

        let model = makeIsolatedModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(find(NSOutlineView.self, in: content))

        func row(named name: String) throws -> Int {
            try XCTUnwrap((0..<outline.numberOfRows).first {
                (outline.item(atRow: $0) as? FileNode)?.name == name
            })
        }

        outline.selectRowIndexes(IndexSet(integer: try row(named: "AGENTS.md")), byExtendingSelection: false)
        let agentsLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.documentURL == agentsURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [agentsLoaded], timeout: 3)
        let editorRevision = model.documentRevision

        outline.selectRowIndexes(IndexSet(integer: try row(named: ".DS_Store")), byExtendingSelection: false)
        let noticeShown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.unsupportedSelectionNotice?.url == dsStoreURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [noticeShown], timeout: 3)
        XCTAssertEqual(model.treeSelectionURL, dsStoreURL.standardizedFileURL)
        XCTAssertEqual(model.currentContent, .document(agentsURL.standardizedFileURL))
        XCTAssertEqual(model.documentRevision, editorRevision)

        let claudeRow = try row(named: "CLAUDE.md")
        let claudeRect = outline.rect(ofRow: claudeRow)
        let clickPoint = outline.convert(NSPoint(x: claudeRect.midX, y: claudeRect.midY), to: nil)
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let menu = try XCTUnwrap(outline.menu(for: rightClick))
        let representedNode = try XCTUnwrap(menu.items.first?.representedObject as? FileNode)
        XCTAssertEqual(representedNode.url, claudeURL.standardizedFileURL)
        XCTAssertEqual(model.treeSelectionURL, dsStoreURL.standardizedFileURL)
        XCTAssertEqual(model.currentContent, .document(agentsURL.standardizedFileURL))
        XCTAssertEqual(model.unsupportedSelectionNotice?.url, dsStoreURL.standardizedFileURL)

        outline.selectRowIndexes(IndexSet(integer: try row(named: "10-Projects")), byExtendingSelection: false)
        XCTAssertEqual(model.treeSelectionURL, folderURL.standardizedFileURL)
        XCTAssertNil(model.unsupportedSelectionNotice)
        XCTAssertEqual(model.currentContent, .document(agentsURL.standardizedFileURL))
        XCTAssertEqual(model.documentRevision, editorRevision)
    }

    private func makeIsolatedModel() -> WorkspaceModel {
        let suiteName = "UnsupportedSelectionNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        if let match = view as? View { return match }
        for subview in view.subviews {
            if let match = find(type, in: subview) { return match }
        }
        return nil
    }
}
