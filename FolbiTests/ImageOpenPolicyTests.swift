import CoreGraphics
import UniformTypeIdentifiers
import XCTest
@testable import Folbi

final class ImageOpenPolicyTests: XCTestCase {
    func testWhitelistedContentIsDisplayableWithoutTrustingExtension() {
        let fixtureNames = [
            "png-no-extension",
            "jpeg.png",
            "gif.txt",
            "heic.bin",
            "webp.jpg",
        ]

        for name in fixtureNames {
            XCTAssertEqual(
                ImageOpenPolicy.evaluate(fixtureURL(name)),
                .displayable,
                "\(name) 应按内容识别为可显示图片"
            )
        }
    }

    func testSVGAndTextAreNotImagesEvenWithImageExtensions() {
        for name in ["vector.png", "notes.webp"] {
            XCTAssertEqual(
                ImageOpenPolicy.evaluate(fixtureURL(name)),
                .notImage,
                "\(name) 应按内容回落文本路径"
            )
        }
    }

    func testPixelLimitIsInclusive() {
        XCTAssertEqual(ImageOpenPolicy.evaluate(fixtureURL("at-limit.png")), .displayable)
        XCTAssertEqual(ImageOpenPolicy.evaluate(fixtureURL("over-limit.png")), .exceedsPixelLimit)
    }

    func testMultiFrameGIFEnforcesCumulativePixelAndFrameLimits() {
        XCTAssertEqual(ImageOpenPolicy.evaluate(fixtureURL("animated.gif")), .displayable)
        XCTAssertEqual(ImageOpenPolicy.evaluate(fixtureURL("over-pixel-limit.gif")), .exceedsPixelLimit)
        XCTAssertEqual(ImageOpenPolicy.evaluate(fixtureURL("over-frame-limit.gif")), .exceedsPixelLimit)
    }

    func testInspectIdentifiesGIFTypeAndNonSquarePixelDimensions() {
        let cases: [(String, CGSize)] = [
            ("animated.gif", CGSize(width: 32, height: 16)),
            ("gif.txt", CGSize(width: 16, height: 16)),
        ]
        for (name, expectedSize) in cases {
            guard case .displayable(_, let typeIdentifier, let pixelSize) = ImageOpenPolicy.inspect(fixtureURL(name)) else {
                return XCTFail("\(name) 应返回可显示检查结果")
            }
            XCTAssertEqual(typeIdentifier, UTType.gif.identifier, name)
            XCTAssertEqual(pixelSize, expectedSize, name)
        }
    }

    func testInspectEnforcesInclusivePixelLimitBoundaries() {
        guard case .displayable(_, let typeIdentifier, let pixelSize) = ImageOpenPolicy.inspect(fixtureURL("at-limit.png")) else {
            return XCTFail("at-limit.png 应在像素上限内")
        }
        XCTAssertEqual(typeIdentifier, UTType.png.identifier)
        XCTAssertEqual(pixelSize, CGSize(width: 10_000, height: 10_000))

        for name in ["over-limit.png", "over-pixel-limit.gif", "over-frame-limit.gif"] {
            guard case .exceedsPixelLimit = ImageOpenPolicy.inspect(fixtureURL(name)) else {
                return XCTFail("\(name) 应返回超出像素或帧数上限")
            }
        }
    }

    func testInspectReturnsNotImageForNonImageFiles() {
        for name in ["vector.png", "notes.webp"] {
            guard case .notImage = ImageOpenPolicy.inspect(fixtureURL(name)) else {
                return XCTFail("\(name) 应返回非图片")
            }
        }
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/\(name)")
    }
}
