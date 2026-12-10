import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class WorkspaceStateIsolationTests: XCTestCase {
    func testEditingDirtyDocumentEmitsZeroTreeAndStatusInvalidations() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        let original = "# Original\n"
        try original.write(to: file, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: file)
        XCTAssertTrue(openedDoc)

        var treeInvalidations = 0
        var statusInvalidations = 0
        var bufferInvalidations = 0
        let cancellables = [
            model.tree.objectWillChange.sink { treeInvalidations += 1 },
            model.status.objectWillChange.sink { statusInvalidations += 1 },
            model.buffer.objectWillChange.sink { bufferInvalidations += 1 }
        ]

        model.text = "# Original\na"
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(treeInvalidations, 0)
        XCTAssertEqual(statusInvalidations, 1)
        XCTAssertEqual(bufferInvalidations, 1)

        model.text = "# Original\nab"
        model.text = "# Original\nabc"
        model.text = "# Original\nabcd"
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(treeInvalidations, 0)
        XCTAssertEqual(statusInvalidations, 1)
        XCTAssertEqual(bufferInvalidations, 4)

        model.text = original
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(treeInvalidations, 0)
        XCTAssertEqual(statusInvalidations, 2)
        XCTAssertEqual(bufferInvalidations, 5)

        withExtendedLifetime(cancellables) {}
    }

    func testUpdatingTreeSelectionEmitsZeroStatusAndBufferInvalidations() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileA = root.appendingPathComponent("a.md")
        let fileB = root.appendingPathComponent("b.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: fileA)
        XCTAssertTrue(openedDoc)

        var treeInvalidations = 0
        var statusInvalidations = 0
        var bufferInvalidations = 0
        let cancellables = [
            model.tree.objectWillChange.sink { treeInvalidations += 1 },
            model.status.objectWillChange.sink { statusInvalidations += 1 },
            model.buffer.objectWillChange.sink { bufferInvalidations += 1 }
        ]

        model.treeSelectionURL = fileB
        model.treeSelectionURL = fileA
        model.treeSelectionURL = fileB
        model.treeSelectionURL = fileB

        XCTAssertEqual(treeInvalidations, 3)
        XCTAssertEqual(statusInvalidations, 0)
        XCTAssertEqual(bufferInvalidations, 0)

        withExtendedLifetime(cancellables) {}
    }

    func testThemeChangeEmitsOnlyStatusInvalidation() {
        let model = makeModel()

        var treeInvalidations = 0
        var statusInvalidations = 0
        var bufferInvalidations = 0
        let cancellables = [
            model.tree.objectWillChange.sink { treeInvalidations += 1 },
            model.status.objectWillChange.sink { statusInvalidations += 1 },
            model.buffer.objectWillChange.sink { bufferInvalidations += 1 }
        ]

        model.selectedTheme = .solarized
        model.selectedTheme = .solarized

        XCTAssertEqual(treeInvalidations, 0)
        XCTAssertEqual(statusInvalidations, 1)
        XCTAssertEqual(bufferInvalidations, 0)

        withExtendedLifetime(cancellables) {}
    }

    func testEditorThemesReturnsCachedInstances() {
        for name in EditorThemeName.allCases {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let first = EditorThemes.theme(name, colorScheme: scheme)
                let second = EditorThemes.theme(name, colorScheme: scheme)
                XCTAssertEqual(first, second)
                XCTAssertTrue(first.background === second.background)
            }
        }
        let creamFirst = EditorThemes.effectiveTheme(
            selected: .default,
            appearanceMode: .folbiCream,
            colorScheme: .light
        )
        let creamSecond = EditorThemes.effectiveTheme(
            selected: .solarized,
            appearanceMode: .folbiCream,
            colorScheme: .dark
        )
        XCTAssertEqual(creamFirst, creamSecond)
        XCTAssertTrue(creamFirst.background === creamSecond.background)
    }

    func testCommittedKeystrokeBenchmarkOn5MiBBufferWith500ExpandedRows() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }

        for index in 0..<499 {
            let sibling = root.appendingPathComponent(String(format: "row-%03d.txt", index))
            try Data().write(to: sibling)
        }

        let targetFile = root.appendingPathComponent("row-499.txt")
        let initialSize = DocumentIO.maximumDocumentBytes - 512
        let initialPayload = String(repeating: "a", count: initialSize)
        try initialPayload.write(to: targetFile, atomically: true, encoding: .utf8)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedDoc = await model.openDocument(at: targetFile)
        XCTAssertTrue(openedDoc)

        let coordinator = FolderTreeView.Coordinator(model: model)
        let outline = NSOutlineView()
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
        XCTAssertGreaterThanOrEqual(outline.numberOfRows, 500)

        model.text = initialPayload + "x"
        XCTAssertTrue(model.isDirty)

        var treeInvalidations = 0
        var statusInvalidations = 0
        var bufferInvalidations = 0
        var sidebarRecomputations = 0
        var menuRecomputations = 0
        let cancellables = [
            model.tree.objectWillChange.sink {
                treeInvalidations += 1
                sidebarRecomputations += 1
                menuRecomputations += 1
            },
            model.status.objectWillChange.sink {
                statusInvalidations += 1
                menuRecomputations += 1
            },
            model.buffer.objectWillChange.sink {
                bufferInvalidations += 1
            }
        ]

        let keystrokeCount = 200
        let clock = ContinuousClock()
        let payloadA = initialPayload + "xa"
        let payloadB = initialPayload + "xab"

        let scopedStart = clock.now
        for index in 0..<keystrokeCount {
            model.text = index.isMultiple(of: 2) ? payloadA : payloadB
        }
        let scopedDuration = scopedStart.duration(to: clock.now)

        XCTAssertEqual(treeInvalidations, 0)
        XCTAssertEqual(statusInvalidations, 0)
        XCTAssertEqual(sidebarRecomputations, 0)
        XCTAssertEqual(menuRecomputations, 0)
        XCTAssertEqual(bufferInvalidations, keystrokeCount)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.text.utf8.count, payloadB.utf8.count)

        let baselineSaved = initialPayload + "x"
        let baselineEdited = initialPayload + "y"
        let targetURL = model.treeSelectionURL
        var monolithicMatches = 0
        let monolithicStart = clock.now
        for _ in 0..<keystrokeCount {
            if baselineEdited != baselineSaved {
                monolithicMatches += 1
            }
            let matchedRow = (0..<outline.numberOfRows).first { row in
                (outline.item(atRow: row) as? FileNode)?.url == targetURL
            }
            if matchedRow != nil {
                monolithicMatches += 1
            }
        }
        let monolithicDuration = monolithicStart.duration(to: clock.now)

        XCTAssertEqual(monolithicMatches, keystrokeCount * 2)
        XCTAssertLessThan(scopedDuration, monolithicDuration)

        withExtendedLifetime(cancellables) {}
    }

    private func makeModel() -> WorkspaceModel {
        let suiteName = "WorkspaceStateIsolationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
