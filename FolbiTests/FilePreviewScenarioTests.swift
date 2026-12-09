import AppKit
import PDFKit
import QuickLookUI
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class FilePreviewScenarioTests: XCTestCase {
    func testFileTreeDisplaysPDFAndExcelAndSavesTextBeforeSwitching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let pdfURL = root.appendingPathComponent("reference.PDF")
        let workbookURL = root.appendingPathComponent("workbook.xlsx")
        let notesURL = root.appendingPathComponent("notes.md")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("reference.pdf"), to: pdfURL)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("workbook.xlsx"), to: workbookURL)
        try "原文".write(to: notesURL, atomically: true, encoding: .utf8)
        let workbookBytes = try Data(contentsOf: workbookURL)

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

        func selectFile(named name: String) throws {
            let row = try XCTUnwrap((0..<outline.numberOfRows).first {
                (outline.item(atRow: $0) as? FileNode)?.name == name
            })
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }

        try selectFile(named: notesURL.lastPathComponent)
        let notesLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.documentURL == notesURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [notesLoaded], timeout: 3)
        XCTAssertEqual(model.text, "原文")
        model.text = "待保存的修改"

        try selectFile(named: pdfURL.lastPathComponent)
        let pdfSelected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.currentContent == .readOnlyPreview(pdfURL.standardizedFileURL, .pdf)
        }, object: nil)
        await fulfillment(of: [pdfSelected], timeout: 3)
        XCTAssertEqual(try String(contentsOf: notesURL, encoding: .utf8), "待保存的修改")
        guard model.documentURL == nil else { return XCTFail("PDF 应在右侧预览，而不是成为可保存的文档") }
        let pdfDisplayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.find(PDFView.self, in: content)?.document?.string == "Folbi PDF preview"
        }, object: nil)
        await fulfillment(of: [pdfDisplayed], timeout: 3)

        try selectFile(named: workbookURL.lastPathComponent)
        let workbookDisplayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let preview = self.find(QLPreviewView.self, in: content)
            return preview?.previewItem?.previewItemURL?.standardizedFileURL == workbookURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [workbookDisplayed], timeout: 3)
        XCTAssertNil(model.documentURL)
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: workbookURL), workbookBytes)

        try selectFile(named: notesURL.lastPathComponent)
        let notesReloaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.documentURL == notesURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [notesReloaded], timeout: 3)
        XCTAssertEqual(model.text, "待保存的修改")
    }

    func testPDFBackgroundColorTracksBrandSkinAndRestoresDefault() {
        let fallback = NSColor.windowBackgroundColor

        XCTAssertEqual(
            FilePreviewView.pdfBackgroundColor(brandSkinEnabled: true, defaultColor: fallback),
            NSColor(BrandPalette.surface)
        )
        XCTAssertEqual(
            FilePreviewView.pdfBackgroundColor(brandSkinEnabled: false, defaultColor: fallback),
            fallback
        )
        XCTAssertEqual(
            FilePreviewView.pdfBackgroundColor(brandSkinEnabled: false),
            .underPageBackgroundColor
        )
    }

    func testUnavailableViewUsesBrandSurfaceWhenEnabled() throws {
        let view = FilePreviewUnavailableView(
            url: URL(fileURLWithPath: "/tmp/sample.pdf"),
            brandSkinEnabled: true
        )
        let renderer = ImageRenderer(content: view.frame(width: 240, height: 120))
        let image = try XCTUnwrap(renderer.nsImage)
        let data = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        let actualColor = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
        let expectedColor = try XCTUnwrap(NSColor(BrandPalette.surface).usingColorSpace(.sRGB))

        XCTAssertEqual(actualColor.redComponent, expectedColor.redComponent, accuracy: 0.02)
        XCTAssertEqual(actualColor.greenComponent, expectedColor.greenComponent, accuracy: 0.02)
        XCTAssertEqual(actualColor.blueComponent, expectedColor.blueComponent, accuracy: 0.02)
    }

    private func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        if let match = view as? View { return match }
        for subview in view.subviews {
            if let match = find(type, in: subview) { return match }
        }
        return nil
    }
}
