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

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/\(name)")
    }
}
