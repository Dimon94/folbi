import XCTest
@testable import Folbi

@MainActor
final class WorkspaceModelImageRoutingTests: XCTestCase {
    func testSelectingImageSetsCurrentImageAndClearsDocument() async {
        let model = WorkspaceModel()
        let opened = await model.openFile(at: fixtureURL("png-no-extension"))
        XCTAssertTrue(opened)
        XCTAssertEqual(model.currentContent, .image(fixtureURL("png-no-extension").standardizedFileURL))
        XCTAssertNil(model.documentURL)
    }

    func testOverLimitImageStillRoutesToImageNotDocument() async {
        // 超限是可显示图片选中态，占位由面板承担；不落文本路径。
        let model = WorkspaceModel()
        let opened = await model.openFile(at: fixtureURL("over-limit.png"))
        XCTAssertTrue(opened)
        XCTAssertEqual(model.currentContent, .image(fixtureURL("over-limit.png").standardizedFileURL))
        XCTAssertNil(model.documentURL)
    }

    func testSelectingTextSetsDocumentAndClearsImage() async {
        let model = WorkspaceModel()
        let openedImage = await model.openFile(at: fixtureURL("png-no-extension"))
        XCTAssertTrue(openedImage)
        let openedText = await model.openFile(at: fixtureURL("notes.webp"))
        XCTAssertTrue(openedText)
        XCTAssertEqual(model.documentURL, fixtureURL("notes.webp").standardizedFileURL)
        XCTAssertEqual(model.currentContent, .document(fixtureURL("notes.webp").standardizedFileURL))
    }

    func testOpeningPDFSymlinkToExecutableCommandIsRejected() async throws {
        let (root, model, cleanup) = try await makeTemporaryWorkspace()
        defer { cleanup() }

        let hiddenDir = root.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: false)
        let commandURL = hiddenDir.appendingPathComponent("marker.command")
        try "#!/bin/sh\necho blocked\n".write(to: commandURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: commandURL.path)

        let symlinkURL = root.appendingPathComponent("report.pdf")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: commandURL)

        XCTAssertNil(FilePreviewFormat(fileURL: symlinkURL))
        let opened = await model.openFile(at: symlinkURL, presentsError: false)
        XCTAssertFalse(opened)
        XCTAssertNil(model.currentContent)
    }

    func testOpeningSymlinkAndFileOutsideWorkspaceRootIsRejected() async throws {
        let (root, model, cleanup) = try await makeTemporaryWorkspace()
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
        let openedSymlink = await model.openFile(at: symlinkURL, presentsError: false)
        XCTAssertFalse(openedSymlink)
        XCTAssertNil(model.currentContent)

        let openedOutside = await model.openFile(at: outsidePDF, presentsError: false)
        XCTAssertFalse(openedOutside)
        XCTAssertNil(model.currentContent)
    }

    func testOpeningBrokenSymlinkAndBundleSymlinksAreRejected() async throws {
        let (root, model, cleanup) = try await makeTemporaryWorkspace()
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
            let opened = await model.openFile(at: candidate, presentsError: false)
            XCTAssertFalse(opened)
            XCTAssertNil(model.currentContent)
        }
    }

    func testOpeningRegularPDFInWorkspaceRoutesToReadOnlyPreview() async throws {
        let (root, model, cleanup) = try await makeTemporaryWorkspace()
        defer { cleanup() }

        let pdfURL = root.appendingPathComponent("reference.pdf")
        try FileManager.default.copyItem(at: previewFixtureURL("reference.pdf"), to: pdfURL)

        XCTAssertEqual(FilePreviewFormat(fileURL: pdfURL), .pdf)
        let opened = await model.openFile(at: pdfURL, presentsError: false)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.currentContent, .readOnlyPreview(pdfURL.standardizedFileURL, .pdf))
        XCTAssertNil(model.documentURL)
    }

    private func makeTemporaryWorkspace() async throws -> (URL, WorkspaceModel, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let suiteName = "WorkspaceModelImageRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(openedRoot)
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
