import AppKit
import XCTest
@testable import Folbi

/// 钉住预览图片加载的分支判定（#16）：边界内可解码 → 本地加载；
/// 缺失/越界/SVG/坏文件/缺上下文/非 http(s) scheme → 占位；
/// http(s) → 默认网络加载分支。
/// 越界用例在错误实现下必失败：若丢掉解析器直接读盘，真实存在的
/// outside.png 会被错误加载而非占位。
final class PreviewImageProviderTests: XCTestCase {
    func testExistingImageInsideRootLoadsLocally() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let load = PreviewImageProvider.classify(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .local(let image) = load else {
            return XCTFail("边界内存在图片应走本地加载，得到 \(load)")
        }
        XCTAssertEqual(image.size, NSSize(width: 2, height: 2))
    }

    func testMissingImageFallsToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let load = PreviewImageProvider.classify(
            url: fixture.rootURL.appendingPathComponent("docs/images/missing.png"),
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("缺失图片应走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "missing.png")
    }

    func testEscapeOutsideRootFailsClosedEvenWhenFileExists() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // outside.png 真实存在且可解码；fail closed 由边界判定决定，与磁盘内容无关。
        let load = PreviewImageProvider.classify(
            url: fixture.outsideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("越界图片必须 fail closed 走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "outside.png")
    }

    func testLocalSVGFallsToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        // SVG 真实存在、可读、在边界内；ticket 裁决本地 SVG 走占位分支。
        let svg = fixture.rootURL.appendingPathComponent("docs/images/vector.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"/>".utf8).write(to: svg)

        let load = PreviewImageProvider.classify(
            url: svg,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("本地 SVG 应走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "vector.svg")
    }

    func testUndecodableImageFallsToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        // 存在、可读、边界内，但内容不是图片：NSImage 解码失败同样占位，不崩溃。
        let corrupt = fixture.rootURL.appendingPathComponent("docs/images/corrupt.png")
        try Data("not an image".utf8).write(to: corrupt)

        let load = PreviewImageProvider.classify(
            url: corrupt,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder = load else {
            return XCTFail("不可解码图片应走占位，得到 \(load)")
        }
    }

    func testRemoteHTTPSURLReturnsPlaceholderWhenOptInIsOff() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let remote = URL(string: "https://example.com/pic.png")!

        let load = PreviewImageProvider.classify(
            url: remote,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("未开启远程图片加载时应走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "pic.png")

        let localLoad = PreviewImageProvider.classify(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            allowRemoteImages: false
        )
        guard case .local = localLoad else {
            return XCTFail("关闭远程图片加载时本地图片仍应正常加载，得到 \(localLoad)")
        }
    }

    func testRemotePublicHTTPSURLLoadsOnlyWhenOptInIsEnabled() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let remote = URL(string: "https://example.com/pic.png")!

        let load = PreviewImageProvider.classify(
            url: remote,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            allowRemoteImages: true
        )

        guard case .remote(let url) = load else {
            return XCTFail("开启远程图片加载后公开 https 图片应走网络加载分支，得到 \(load)")
        }
        XCTAssertEqual(url, remote)
    }

    func testRemoteInsecureAndNonPublicURLsAreRejectedEvenWhenOptInIsEnabled() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let rejectedURLs = [
            "http://example.com/pic.png",
            "https://user:pass@example.com/pic.png",
            "https://user@example.com/pic.png",
            "https://localhost:18443/ssrf-marker.png",
            "https://sub.localhost/pic.png",
            "https://printer.local/pic.png",
            "https://metadata.google.internal/pic.png",
            "https://intranet/pic.png",
            "https://127.0.0.1/pic.png",
            "https://127.1/pic.png",
            "https://2130706433/pic.png",
            "https://0.0.0.0/pic.png",
            "https://10.0.0.1/pic.png",
            "https://172.16.0.1/pic.png",
            "https://192.168.1.1/pic.png",
            "https://169.254.169.254/latest/meta-data/",
            "https://100.64.0.1/pic.png",
            "https://[::1]/pic.png",
            "https://[fe80::1]/pic.png",
            "https://[fc00::1]/pic.png",
            "https://[fd12:3456::1]/pic.png",
            "https://[::ffff:127.0.0.1]/pic.png",
            "https://[::ffff:169.254.169.254]/pic.png",
            "https://[::ffff:10.0.0.1]/pic.png",
        ]

        for raw in rejectedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            let load = PreviewImageProvider.classify(
                url: url,
                documentURL: fixture.documentURL,
                rootURL: fixture.rootURL,
                allowRemoteImages: true
            )
            guard case .placeholder = load else {
                return XCTFail("非公开或不安全远程 URL 应被拒绝：\(raw)，得到 \(load)")
            }
        }
    }

    func testRemotePublicIPLiteralsAreAllowedWhenOptInIsEnabled() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let allowedURLs = [
            "https://93.184.216.34/pic.png",
            "https://[2606:2800:220:1:248:1893:25c8:1946]/pic.png",
        ]

        for raw in allowedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            let load = PreviewImageProvider.classify(
                url: url,
                documentURL: fixture.documentURL,
                rootURL: fixture.rootURL,
                allowRemoteImages: true
            )
            guard case .remote(let resolved) = load else {
                return XCTFail("公开 IP 字面量在开启远程图片加载后应允许：\(raw)，得到 \(load)")
            }
            XCTAssertEqual(resolved, url)
        }
    }

    func testDNSResolutionValidationBlocksPrivateAndReboundAddresses() throws {
        let publicURL = try XCTUnwrap(URL(string: "https://images.example.com/pic.png"))

        XCTAssertNotNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in ["93.184.216.34"] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in ["127.0.0.1"] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in ["169.254.169.254"] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in ["::ffff:127.0.0.1"] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in ["93.184.216.34", "10.0.0.5"] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in [] }
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateAndResolve(publicURL) { _ in nil }
        )
    }

    func testRedirectValidationBlocksDowngradePrivateAndLimitExceeded() throws {
        let publicRedirect = try XCTUnwrap(URL(string: "https://cdn.example.com/pic.png"))
        let httpDowngrade = try XCTUnwrap(URL(string: "http://cdn.example.com/pic.png"))
        let privateRedirect = try XCTUnwrap(URL(string: "https://169.254.169.254/latest/meta-data/"))

        XCTAssertEqual(
            HardenedRemoteImageLoader.validateRedirect(
                currentRedirectCount: 0,
                newURL: publicRedirect,
                resolver: { _ in ["93.184.216.34"] }
            ),
            publicRedirect
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateRedirect(
                currentRedirectCount: 0,
                newURL: publicRedirect,
                resolver: { _ in ["127.0.0.1"] }
            )
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateRedirect(
                currentRedirectCount: 0,
                newURL: httpDowngrade,
                resolver: { _ in ["93.184.216.34"] }
            )
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateRedirect(
                currentRedirectCount: 0,
                newURL: privateRedirect,
                resolver: { _ in ["93.184.216.34"] }
            )
        )
        XCTAssertNil(
            HardenedRemoteImageLoader.validateRedirect(
                currentRedirectCount: HardenedRemoteImageLoader.maxRedirects,
                newURL: publicRedirect,
                resolver: { _ in ["93.184.216.34"] }
            )
        )
    }

    func testEphemeralSessionConfigurationDisablesSharedState() {
        let configuration = HardenedRemoteImageLoader.makeEphemeralConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, HardenedRemoteImageLoader.requestTimeout)
        XCTAssertEqual(configuration.timeoutIntervalForResource, HardenedRemoteImageLoader.resourceTimeout)
    }

    func testDecodeValidatedImageEnforcesImageOpenPolicy() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let validData = try Data(contentsOf: fixture.insideImageURL)
        XCTAssertNotNil(HardenedRemoteImageLoader.decodeValidatedImage(from: validData))
        XCTAssertNil(HardenedRemoteImageLoader.decodeValidatedImage(from: Data("not an image".utf8)))
        XCTAssertNil(
            HardenedRemoteImageLoader.decodeValidatedImage(
                from: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"/>".utf8)
            )
        )

        let overLimitURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/over-limit.png")
        let overLimitData = try Data(contentsOf: overLimitURL)
        XCTAssertNil(HardenedRemoteImageLoader.decodeValidatedImage(from: overLimitData))
    }

    func testUnsupportedSchemeFallsToPlaceholder() {
        let unsupported = URL(string: "ftp://example.com/pic.png")!

        let load = PreviewImageProvider.classify(
            url: unsupported,
            documentURL: nil,
            rootURL: nil,
            allowRemoteImages: true
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("非 http(s) scheme 应 fail closed 走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "pic.png")
    }

    func testNilURLFallsToPlaceholder() {
        let load = PreviewImageProvider.classify(url: nil, documentURL: nil, rootURL: nil)

        guard case .placeholder(let name) = load else {
            return XCTFail("空 URL 应走占位，得到 \(load)")
        }
        XCTAssertNil(name)
    }

    func testMissingContextFailsClosedForLocalButKeepsRemoteWhenOptInEnabled() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let local = PreviewImageProvider.classify(
            url: fixture.insideImageURL,
            documentURL: nil,
            rootURL: nil
        )
        guard case .placeholder = local else {
            return XCTFail("缺少文档/根文件夹上下文时本地图片应 fail closed，得到 \(local)")
        }

        let remote = URL(string: "https://example.com/pic.png")!
        let gated = PreviewImageProvider.classify(url: remote, documentURL: nil, rootURL: nil)
        guard case .placeholder = gated else {
            return XCTFail("未开启远程图片加载时应走占位，得到 \(gated)")
        }

        let network = PreviewImageProvider.classify(
            url: remote,
            documentURL: nil,
            rootURL: nil,
            allowRemoteImages: true
        )
        guard case .remote = network else {
            return XCTFail("远程图片不依赖本地上下文，开启后仍应走网络加载分支，得到 \(network)")
        }
    }

    private struct Fixture {
        let baseURL: URL
        let rootURL: URL
        let documentURL: URL
        let insideImageURL: URL
        let outsideImageURL: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: baseURL)
        }
    }

    /// 目录结构：base/outside.png 在根文件夹之外；root/docs/note.md 是当前文档。
    private func makeFixture() throws -> Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        let images = docs.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try Data("# note".utf8).write(to: docs.appendingPathComponent("note.md"))
        let inside = images.appendingPathComponent("pic.png")
        try writePNG(to: inside)
        let outside = base.appendingPathComponent("outside.png")
        try writePNG(to: outside)
        return Fixture(
            baseURL: base,
            rootURL: root,
            documentURL: docs.appendingPathComponent("note.md"),
            insideImageURL: inside,
            outsideImageURL: outside
        )
    }

    /// 2x2 真实 PNG：NSImage 可解码，区别于「存在但不可解码」分支。
    private func writePNG(to url: URL) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        let data = try XCTUnwrap(rep?.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}
