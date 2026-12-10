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

    func testAsyncPDFLoadRunsOffMainThreadAndCancelsStaleTask() async throws {
        let pdfURL = previewFixtureURL("reference.pdf")
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let ranOnMainThread = PreviewLockedBox<Bool?>(nil)

        let cancelledTask = Task { @MainActor in
            await FilePreviewView.loadAsync(url: pdfURL, format: .pdf, revision: 1) { url, format, revision in
                ranOnMainThread.withLock { $0 = Thread.isMainThread }
                started.signal()
                release.wait()
                return FilePreviewView.load(url: url, format: format, revision: revision)
            }
        }

        await Task.detached {
            started.wait()
        }.value

        XCTAssertEqual(ranOnMainThread.value, false)

        cancelledTask.cancel()
        release.signal()
        let cancelledResult = await cancelledTask.value
        XCTAssertNil(cancelledResult)

        let loaded = await FilePreviewView.loadAsync(url: pdfURL, format: .pdf, revision: 2)
        guard case .pdf(let document) = loaded else {
            return XCTFail("有效 PDF 应异步加载为就绪文档")
        }
        XCTAssertEqual(document.string, "Folbi PDF preview")
    }

    func testLockedPDFReturnsLockedFallbackWithoutMountingPDFView() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let lockedURL = root.appendingPathComponent("contract-locked.pdf")
        let sourceDocument = try XCTUnwrap(PDFDocument(url: previewFixtureURL("reference.pdf")))
        let wroteLocked = sourceDocument.write(to: lockedURL, withOptions: [
            .userPasswordOption: "secret",
            .ownerPasswordOption: "secret",
        ])
        XCTAssertTrue(wroteLocked)

        guard case .lockedPDF = FilePreviewView.load(url: lockedURL, format: .pdf) else {
            return XCTFail("加密 PDF 应返回 lockedPDF 状态")
        }

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedLocked = await model.openFile(at: lockedURL)
        XCTAssertTrue(openedLocked)
        XCTAssertNil(model.documentURL)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(find(PDFView.self, in: content))
    }

    func testEncryptedPDFInlineUnlockSuccessAndFailure() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let encryptedURL = root.appendingPathComponent("contract-locked.pdf")
        let source = try XCTUnwrap(PDFDocument(url: previewFixtureURL("reference.pdf")))
        let wrote = source.write(to: encryptedURL, withOptions: [
            .userPasswordOption: "folbi-pass",
            .ownerPasswordOption: "folbi-owner"
        ])
        XCTAssertTrue(wrote)

        let loadedState = await FilePreviewView.loadAsync(url: encryptedURL, format: .pdf)
        guard case .lockedPDF(let lockedDocument) = loadedState else {
            return XCTFail("Expected lockedPDF state for encrypted PDF")
        }
        XCTAssertTrue(lockedDocument.isLocked)
        XCTAssertFalse(FilePreviewView.unlockPDF(lockedDocument, password: "wrong-password"))
        XCTAssertTrue(lockedDocument.isLocked)
        XCTAssertTrue(FilePreviewView.unlockPDF(lockedDocument, password: "folbi-pass"))
        XCTAssertFalse(lockedDocument.isLocked)
        XCTAssertEqual(lockedDocument.string, "Folbi PDF preview")

        let model = makeModel()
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

        let revisionBeforeReload = model.previewRevision
        model.reloadActivePreview()
        XCTAssertEqual(model.previewRevision, revisionBeforeReload + 1)
    }

    func testOfficePreflightRejectsMissingEmptyAndCorruptFilesAndAcceptsValidHeaders() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let missingURL = root.appendingPathComponent("missing.xlsx")
        guard case .missingFile = FilePreviewView.load(url: missingURL, format: .office) else {
            return XCTFail("缺失 Office 文件应返回 missingFile")
        }

        let emptyURL = root.appendingPathComponent("empty.xlsx")
        try Data().write(to: emptyURL)
        guard case .unreadableFile = FilePreviewView.load(url: emptyURL, format: .office) else {
            return XCTFail("空字节 Office 文件应返回 unreadableFile")
        }

        let corruptURL = root.appendingPathComponent("corrupt.xlsx")
        try Data("not a valid office container".utf8).write(to: corruptURL)
        guard case .unreadableFile = FilePreviewView.load(url: corruptURL, format: .office) else {
            return XCTFail("损坏的 Office 文件应返回 unreadableFile")
        }

        let validZipURL = previewFixtureURL("workbook.xlsx")
        guard case .office(let resolvedZipURL, let revision) = FilePreviewView.load(url: validZipURL, format: .office, revision: 3) else {
            return XCTFail("有效的 OOXML 文件应通过预检")
        }
        XCTAssertEqual(resolvedZipURL, validZipURL)
        XCTAssertEqual(revision, 3)

        let validOLE2URL = root.appendingPathComponent("legacy.doc")
        try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00]).write(to: validOLE2URL)
        guard case .office = FilePreviewView.load(url: validOLE2URL, format: .office) else {
            return XCTFail("有效的 OLE2 Office 文件应通过预检")
        }

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedCorrupt = await model.openFile(at: corruptURL)
        XCTAssertTrue(openedCorrupt)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(find(QLPreviewView.self, in: content))
    }

    func testFSEventsReloadsActivePreviewOnDiskEditAndDeletion() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }

        let pdfURL = root.appendingPathComponent("report.pdf")
        try FileManager.default.copyItem(at: previewFixtureURL("reference.pdf"), to: pdfURL)
        let unrelatedURL = root.appendingPathComponent("other.txt")
        try Data("hello".utf8).write(to: unrelatedURL)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
        let openedPDF = await model.openFile(at: pdfURL)
        XCTAssertTrue(openedPDF)
        XCTAssertNil(model.documentURL)

        let initialRevision = model.previewRevision
        try Data("changed".utf8).write(to: unrelatedURL)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        await model.waitForTreeRefreshIdle()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.previewRevision, initialRevision)

        var updatedPDFBytes = try Data(contentsOf: pdfURL)
        updatedPDFBytes.append(contentsOf: "\n".utf8)
        try updatedPDFBytes.write(to: pdfURL, options: .atomic)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        let editReloaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.previewRevision > initialRevision
        }, object: nil)
        await fulfillment(of: [editReloaded], timeout: 3)
        let revisionAfterEdit = model.previewRevision

        try FileManager.default.removeItem(at: pdfURL)
        model.handleFileSystemChange(.directories([root.path: .children]), watchedURLs: [root])
        let deleteReloaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.previewRevision > revisionAfterEdit
        }, object: nil)
        await fulfillment(of: [deleteReloaded], timeout: 3)
        guard case .missingFile = FilePreviewView.load(url: pdfURL, format: .pdf) else {
            return XCTFail("删除后的预览文件应判定为 missingFile")
        }
    }

    func testReclickingActivePreviewRowInSidebarTriggersReload() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pdfURL = root.appendingPathComponent("reference.pdf")
        try FileManager.default.copyItem(at: previewFixtureURL("reference.pdf"), to: pdfURL)

        let model = makeModel()
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)

        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(find(NSOutlineView.self, in: content))

        let row = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? FileNode)?.name == pdfURL.lastPathComponent
        })
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        let pdfSelected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.previewURL == pdfURL.standardizedFileURL
        }, object: nil)
        await fulfillment(of: [pdfSelected], timeout: 3)

        let revisionBeforeReclick = model.previewRevision
        XCTAssertNotNil(outline.action)
        outline.sendAction(outline.action, to: outline.target)
        let reclicked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            model.previewRevision > revisionBeforeReclick
        }, object: nil)
        await fulfillment(of: [reclicked], timeout: 3)

        let revisionBeforeDirectOpen = model.previewRevision
        let reopened = await model.openFile(at: pdfURL)
        XCTAssertTrue(reopened)
        XCTAssertEqual(model.previewRevision, revisionBeforeDirectOpen + 1)
    }

    private func previewFixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview/\(name)")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func makeModel() -> WorkspaceModel {
        let suiteName = "FilePreviewScenarioTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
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

private final class PreviewLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
