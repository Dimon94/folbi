import XCTest
@testable import Folbi

@MainActor
final class WorkspaceModelImageRoutingTests: XCTestCase {
    func testSelectingImageSetsCurrentImageAndClearsDocument() {
        let model = WorkspaceModel()
        XCTAssertTrue(model.openFile(at: fixtureURL("png-no-extension")))
        XCTAssertEqual(model.currentContent, .image(fixtureURL("png-no-extension").standardizedFileURL))
        XCTAssertNil(model.documentURL)
    }

    func testOverLimitImageStillRoutesToImageNotDocument() {
        // 超限是可显示图片选中态，占位由面板承担；不落文本路径。
        let model = WorkspaceModel()
        XCTAssertTrue(model.openFile(at: fixtureURL("over-limit.png")))
        XCTAssertEqual(model.currentContent, .image(fixtureURL("over-limit.png").standardizedFileURL))
        XCTAssertNil(model.documentURL)
    }

    func testSelectingTextSetsDocumentAndClearsImage() {
        let model = WorkspaceModel()
        XCTAssertTrue(model.openFile(at: fixtureURL("png-no-extension")))
        XCTAssertTrue(model.openFile(at: fixtureURL("notes.webp")))
        XCTAssertEqual(model.documentURL, fixtureURL("notes.webp").standardizedFileURL)
        XCTAssertEqual(model.currentContent, .document(fixtureURL("notes.webp").standardizedFileURL))
    }

    func testOpeningPDFSymlinkToExecutableCommandIsRejected() throws {
        let (root, model, cleanup) = try makeTemporaryWorkspace()
        defer { cleanup() }

        let hiddenDir = root.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: false)
        let commandURL = hiddenDir.appendingPathComponent("marker.command")
        try "#!/bin/sh\necho blocked\n".write(to: commandURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: commandURL.path)

        let symlinkURL = root.appendingPathComponent("report.pdf")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: commandURL)

        XCTAssertNil(FilePreviewFormat(fileURL: symlinkURL))
        XCTAssertFalse(model.openFile(at: symlinkURL, presentsError: false))
        XCTAssertNil(model.currentContent)
    }

    func testOpeningSymlinkAndFileOutsideWorkspaceRootIsRejected() throws {
        let (root, model, cleanup) = try makeTemporaryWorkspace()
        defer { cleanup() }

        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsidePDF = outsideDir.appendingPathComponent("outside.pdf")
        try FileManager.default.copyItem(at: previewFixtureURL("reference.pdf"), to: outsidePDF)

        let symlinkURL = root.appendingPathComponent("escaped.pdf")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsidePDF)

        XCTAssertNil(FilePreviewFormat(fileURL: symlinkURL))
        XCTAssertFalse(model.openFile(at: symlinkURL, presentsError: false))
        XCTAssertNil(model.currentContent)

        XCTAssertFalse(model.openFile(at: outsidePDF, presentsError: false))
        XCTAssertNil(model.currentContent)
    }

    func testOpeningBrokenSymlinkAndBundleSymlinksAreRejected() throws {
        let (root, model, cleanup) = try makeTemporaryWorkspace()
        defer { cleanup() }

        let brokenLink = root.appendingPathComponent("broken.pdf")
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: root.appendingPathComponent("nonexistent.pdf")
        )

        let bundleURL = root.appendingPathComponent("Disguised.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: false)
        let pdfBundleLink = root.appendingPathComponent("app.pdf")
        let docxBundleLink = root.appendingPathComponent("app.docx")
        try FileManager.default.createSymbolicLink(at: pdfBundleLink, withDestinationURL: bundleURL)
        try FileManager.default.createSymbolicLink(at: docxBundleLink, withDestinationURL: bundleURL)

        for candidate in [brokenLink, pdfBundleLink, docxBundleLink] {
            XCTAssertNil(FilePreviewFormat(fileURL: candidate))
            XCTAssertFalse(model.openFile(at: candidate, presentsError: false))
            XCTAssertNil(model.currentContent)
        }
    }

    func testOpeningRegularPDFInWorkspaceRoutesToReadOnlyPreview() throws {
        let (root, model, cleanup) = try makeTemporaryWorkspace()
        defer { cleanup() }

        let pdfURL = root.appendingPathComponent("reference.pdf")
        try FileManager.default.copyItem(at: previewFixtureURL("reference.pdf"), to: pdfURL)

        XCTAssertEqual(FilePreviewFormat(fileURL: pdfURL), .pdf)
        XCTAssertTrue(model.openFile(at: pdfURL, presentsError: false))
        XCTAssertEqual(model.currentContent, .readOnlyPreview(pdfURL.standardizedFileURL, .pdf))
        XCTAssertNil(model.documentURL)
    }

    private func makeTemporaryWorkspace() throws -> (URL, WorkspaceModel, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let suiteName = "WorkspaceModelImageRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        XCTAssertTrue(model.openRootFolder(root, presentsError: false))
        return (root, model, {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/\(name)")
    }

    private func previewFixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/FilePreview/\(name)")
    }
}
