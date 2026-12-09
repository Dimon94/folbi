import AppKit
import PDFKit
import QuickLookUI
import SwiftUI
import XCTest
@testable import Folbi

@MainActor
final class FilePreviewScenarioTests: XCTestCase {
    func testFileTreeDisplaysPDFAndExcelAndSavesTextBeforeSwitching() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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

    func testAsyncPDFLoadingRunsOffMainThread() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let pdfURL = fixtures.appendingPathComponent("reference.pdf")

        let threadProbe = ThreadProbe()
        let result = await FilePreviewLoader.loadAsync(url: pdfURL, format: .pdf) { url, format in
            threadProbe.record(isMainThread: Thread.isMainThread)
            return FilePreviewLoader.load(url: url, format: format)
        }

        XCTAssertEqual(threadProbe.recordedMainThread, false)
        guard case .pdfReady(let document) = result else {
            return XCTFail("Expected pdfReady state for valid PDF")
        }
        XCTAssertEqual(document.string, "Folbi PDF preview")
    }

    func testEncryptedPDFInlineUnlockSuccessAndFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let source = try XCTUnwrap(PDFDocument(url: fixtures.appendingPathComponent("reference.pdf")))
        let encryptedURL = root.appendingPathComponent("contract-locked.pdf")
        let wrote = source.write(to: encryptedURL, withOptions: [
            .userPasswordOption: "folbi-pass",
            .ownerPasswordOption: "folbi-owner"
        ])
        XCTAssertTrue(wrote)

        let loadedState = await FilePreviewLoader.loadAsync(url: encryptedURL, format: .pdf)
        guard case .pdfLocked(let lockedDocument) = loadedState else {
            return XCTFail("Expected pdfLocked state for encrypted PDF")
        }
        XCTAssertTrue(lockedDocument.isLocked)
        XCTAssertFalse(FilePreviewLoader.unlockPDF(lockedDocument, password: "wrong-password"))
        XCTAssertTrue(lockedDocument.isLocked)
        XCTAssertTrue(FilePreviewLoader.unlockPDF(lockedDocument, password: "folbi-pass"))
        XCTAssertFalse(lockedDocument.isLocked)
        XCTAssertEqual(lockedDocument.string, "Folbi PDF preview")

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedPDF = await model.openFile(at: encryptedURL)
        XCTAssertTrue(openedPDF)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()

        let unlockFieldShown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.find(NSSecureTextField.self, in: content) != nil
        }, object: nil)
        await fulfillment(of: [unlockFieldShown], timeout: 3)
        XCTAssertNil(find(PDFView.self, in: content))
    }

    func testOfficeValidationFallbackForMissingEmptyAndCorruptFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let validURL = fixtures.appendingPathComponent("workbook.xlsx")
        let missingURL = root.appendingPathComponent("missing.xlsx")
        let emptyURL = root.appendingPathComponent("empty.xlsx")
        let corruptURL = root.appendingPathComponent("corrupt.docx")
        try Data().write(to: emptyURL)
        try Data("not-a-valid-office-container".utf8).write(to: corruptURL)

        guard case .officeReady = await FilePreviewLoader.loadAsync(url: validURL, format: .office) else {
            return XCTFail("Expected officeReady for valid workbook.xlsx")
        }
        guard case .missing = await FilePreviewLoader.loadAsync(url: missingURL, format: .office) else {
            return XCTFail("Expected missing state for non-existent Office file")
        }
        guard case .failed = await FilePreviewLoader.loadAsync(url: emptyURL, format: .office) else {
            return XCTFail("Expected failed state for 0-byte Office file")
        }
        guard case .failed = await FilePreviewLoader.loadAsync(url: corruptURL, format: .office) else {
            return XCTFail("Expected failed state for corrupt Office file")
        }

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        _ = await model.openRootFolder(root, presentsError: false)
        _ = await model.openFile(at: corruptURL)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(find(QLPreviewView.self, in: content))
    }

    func testExternalDiskChangeSetsBannerWithoutReloadingUntilManualReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let pdfURL = root.appendingPathComponent("report.pdf")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("reference.pdf"), to: pdfURL)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedPDF = await model.openFile(at: pdfURL)
        XCTAssertTrue(openedPDF)

        let initialRevision = model.previewRevision
        XCTAssertFalse(model.hasPreviewExternalChange)
        XCTAssertFalse(model.isPreviewFileMissing)

        var updatedBytes = try Data(contentsOf: pdfURL)
        updatedBytes.append(contentsOf: Data("\n% updated".utf8))
        try updatedBytes.write(to: pdfURL, options: .atomic)

        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForPreviewReconcileIdle()

        XCTAssertTrue(model.hasPreviewExternalChange)
        XCTAssertFalse(model.isPreviewFileMissing)
        XCTAssertEqual(model.previewRevision, initialRevision)

        model.reloadPreview()
        XCTAssertFalse(model.hasPreviewExternalChange)
        XCTAssertFalse(model.isPreviewFileMissing)
        XCTAssertEqual(model.previewRevision, initialRevision + 1)

        updatedBytes.append(contentsOf: Data("\n% updated again".utf8))
        try updatedBytes.write(to: pdfURL, options: .atomic)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForPreviewReconcileIdle()
        XCTAssertTrue(model.hasPreviewExternalChange)

        let reopened = await model.openFile(at: pdfURL)
        XCTAssertTrue(reopened)
        XCTAssertFalse(model.hasPreviewExternalChange)
        XCTAssertEqual(model.previewRevision, initialRevision + 2)
    }

    func testDeletingActivePreviewFileSetsMissingStateAndReloadRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview")
        let pdfURL = root.appendingPathComponent("ephemeral.pdf")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("reference.pdf"), to: pdfURL)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        _ = await model.openRootFolder(root, presentsError: false)
        _ = await model.openFile(at: pdfURL)
        XCTAssertFalse(model.isPreviewFileMissing)

        try FileManager.default.removeItem(at: pdfURL)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForPreviewReconcileIdle()

        XCTAssertTrue(model.isPreviewFileMissing)
        XCTAssertFalse(model.hasPreviewExternalChange)

        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("reference.pdf"), to: pdfURL)
        let revisionBeforeReload = model.previewRevision
        model.reloadPreview()

        XCTAssertFalse(model.isPreviewFileMissing)
        XCTAssertFalse(model.hasPreviewExternalChange)
        XCTAssertEqual(model.previewRevision, revisionBeforeReload + 1)
    }

    func testPDFBackgroundColorTracksBrandSkinAndRestoresDefault() {
        let cream = SurfaceTheme.resolve(appearanceMode: .folbiCream, selectedTheme: .default, colorScheme: .light)
        let native = SurfaceTheme.resolve(appearanceMode: .system, selectedTheme: .default, colorScheme: .light)
        XCTAssertEqual(FilePreviewView.pdfBackgroundColor(surfaceTheme: cream), NSColor(BrandPalette.surface))
        XCTAssertEqual(FilePreviewView.pdfBackgroundColor(surfaceTheme: native), .underPageBackgroundColor)
    }

    func testUnavailableViewUsesBrandSurfaceWhenEnabled() throws {
        let theme = SurfaceTheme.resolve(appearanceMode: .folbiCream, selectedTheme: .default, colorScheme: .light)
        let view = FilePreviewUnavailableView(url: URL(fileURLWithPath: "/tmp/sample.pdf"), surfaceTheme: theme)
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

private final class ThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    var recordedMainThread: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func record(isMainThread: Bool) {
        lock.lock()
        value = isMainThread
        lock.unlock()
    }
}
