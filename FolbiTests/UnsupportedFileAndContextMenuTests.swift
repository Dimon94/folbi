import AppKit
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class UnsupportedFileAndContextMenuTests: XCTestCase {
    func testOpeningNonUTF8BinaryFileSetsUnsupportedStateWithoutAlert() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let notesURL = root.appendingPathComponent("AGENTS.md")
        let dsStoreURL = root.appendingPathComponent(".DS_Store")
        let nextURL = root.appendingPathComponent("INDEX.md")
        try "# Agents\n".write(to: notesURL, atomically: true, encoding: .utf8)
        try Data([0x00, 0x00, 0x00, 0x01, 0x42, 0x75, 0x64, 0x31, 0xFF, 0xFE]).write(to: dsStoreURL)
        try "# Index\n".write(to: nextURL, atomically: true, encoding: .utf8)

        let model = WorkspaceModel()
        let openedNotes = await model.openFile(at: notesURL)
        XCTAssertTrue(openedNotes)
        XCTAssertEqual(model.documentURL, notesURL.standardizedFileURL)

        let openedDSStore = await model.openFile(at: dsStoreURL)
        XCTAssertTrue(openedDSStore)
        XCTAssertEqual(
            model.currentContent,
            .unsupportedFile(dsStoreURL.standardizedFileURL, reason: FolbiError.notUTF8.localizedDescription)
        )
        XCTAssertEqual(model.treeSelectionURL, dsStoreURL.standardizedFileURL)
        XCTAssertNil(model.documentURL)
        XCTAssertEqual(model.text, "")

        let openedNext = await model.openFile(at: nextURL)
        XCTAssertTrue(openedNext)
        XCTAssertEqual(model.currentContent, .document(nextURL.standardizedFileURL))
        XCTAssertEqual(model.treeSelectionURL, nextURL.standardizedFileURL)
        XCTAssertEqual(model.text, "# Index\n")
    }

    func testOpeningOversizedFileSetsUnsupportedStateWithFileTooLargeReason() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let oversizedURL = root.appendingPathComponent("large.log")
        try Data(repeating: 0x61, count: DocumentIO.maximumDocumentBytes + 1).write(to: oversizedURL)

        let model = WorkspaceModel()
        let opened = await model.openFile(at: oversizedURL)

        XCTAssertTrue(opened)
        XCTAssertEqual(
            model.currentContent,
            .unsupportedFile(
                oversizedURL.standardizedFileURL,
                reason: FolbiError.fileTooLarge(maximumBytes: DocumentIO.maximumDocumentBytes).localizedDescription
            )
        )
        XCTAssertEqual(model.treeSelectionURL, oversizedURL.standardizedFileURL)
        XCTAssertNil(model.documentURL)
    }

    func testOpeningNonRegularFileSetsUnsupportedStateWithNotRegularFileReason() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let directoryURL = root.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)

        let model = WorkspaceModel()
        let opened = await model.openFile(at: directoryURL)

        XCTAssertTrue(opened)
        XCTAssertEqual(
            model.currentContent,
            .unsupportedFile(directoryURL.standardizedFileURL, reason: FolbiError.notRegularFile.localizedDescription)
        )
        XCTAssertEqual(model.treeSelectionURL, directoryURL.standardizedFileURL)
        XCTAssertNil(model.documentURL)
    }

    func testOpeningMissingFileSetsUnsupportedStateWithoutAlert() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let missingURL = root.appendingPathComponent("missing.txt")
        let model = WorkspaceModel()
        let opened = await model.openFile(at: missingURL)

        XCTAssertTrue(opened)
        guard case .unsupportedFile(let url, let reason) = model.currentContent else {
            return XCTFail("Expected unsupportedFile content for missing file")
        }
        XCTAssertEqual(url, missingURL.standardizedFileURL)
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(model.treeSelectionURL, missingURL.standardizedFileURL)
        XCTAssertNil(model.documentURL)
    }

    func testRightClickingUnselectedRowReturnsMenuForClickedRowWithoutChangingSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "UnsupportedFileAndContextMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dsStoreURL = root.appendingPathComponent(".DS_Store")
        let agentsURL = root.appendingPathComponent("AGENTS.md")
        try Data([0x00, 0x00, 0x00, 0x01, 0xFF, 0xFE]).write(to: dsStoreURL)
        try "# Agents\n".write(to: agentsURL, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(find(NSOutlineView.self, in: content))

        let agentsRow = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? FileNode)?.name == agentsURL.lastPathComponent
        })
        let dsStoreRow = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? FileNode)?.name == dsStoreURL.lastPathComponent
        })

        outline.selectRowIndexes(IndexSet(integer: agentsRow), byExtendingSelection: false)
        let agentsLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.documentURL == agentsURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [agentsLoaded], timeout: 3)

        let rowRect = outline.rect(ofRow: dsStoreRow)
        let pointInWindow = outline.convert(NSPoint(x: rowRect.midX, y: rowRect.midY), to: nil)
        let rightClickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))

        let menu = try XCTUnwrap(outline.menu(for: rightClickEvent))
        let actionItems = menu.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(
            actionItems.map(\.title),
            ["新建文件…", "新建文件夹…", "复制绝对路径", "复制相对路径", "在 Finder 中显示", "重命名", "移到废纸篓"]
        )
        for item in actionItems {
            XCTAssertEqual((item.representedObject as? FileNode)?.url, dsStoreURL.standardizedFileURL)
        }
        XCTAssertEqual(outline.selectedRowIndexes, IndexSet(integer: agentsRow))
        XCTAssertEqual(model.treeSelectionURL, agentsURL.standardizedFileURL)
        XCTAssertEqual(model.currentContent, .document(agentsURL.standardizedFileURL))
        XCTAssertEqual(model.documentURL, agentsURL.standardizedFileURL)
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
