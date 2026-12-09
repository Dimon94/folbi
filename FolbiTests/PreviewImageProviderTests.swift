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

    func testOverLimitImageFallsToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let overLimit = fixture.rootURL.appendingPathComponent("docs/images/over-limit.png")
        try FileManager.default.copyItem(at: policyFixtureURL("over-limit.png"), to: overLimit)

        let load = PreviewImageProvider.classify(
            url: overLimit,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("超过 1 亿像素的图片应走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "over-limit.png")
    }

    func testSymlinkedSVGFallsToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let svg = fixture.rootURL.appendingPathComponent("docs/images/vector.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"/>".utf8).write(to: svg)
        let link = fixture.rootURL.appendingPathComponent("docs/images/pic-link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: svg)

        let load = PreviewImageProvider.classify(
            url: link,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .placeholder(let name) = load else {
            return XCTFail("指向 SVG 的符号链接应走占位，得到 \(load)")
        }
        XCTAssertEqual(name, "pic-link.png")
    }

    func testNonWhitelistedFormatsWithImageExtensionFallToPlaceholder() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let fakeVector = fixture.rootURL.appendingPathComponent("docs/images/vector.png")
        try FileManager.default.copyItem(at: policyFixtureURL("vector.png"), to: fakeVector)
        let vectorLoad = PreviewImageProvider.classify(
            url: fakeVector,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )
        guard case .placeholder(let vectorName) = vectorLoad else {
            return XCTFail("伪装成 .png 的 SVG 应走占位，得到 \(vectorLoad)")
        }
        XCTAssertEqual(vectorName, "vector.png")

        let fakeTIFF = fixture.rootURL.appendingPathComponent("docs/images/disguised-tiff.png")
        try writeTIFF(to: fakeTIFF)
        let tiffLoad = PreviewImageProvider.classify(
            url: fakeTIFF,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )
        guard case .placeholder(let tiffName) = tiffLoad else {
            return XCTFail("伪装成 .png 的 TIFF 应走占位，得到 \(tiffLoad)")
        }
        XCTAssertEqual(tiffName, "disguised-tiff.png")
    }

    func testValidImageWithoutExtensionLoadsLocally() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let noExt = fixture.rootURL.appendingPathComponent("docs/images/png-no-extension")
        try FileManager.default.copyItem(at: policyFixtureURL("png-no-extension"), to: noExt)

        let load = PreviewImageProvider.classify(
            url: noExt,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )

        guard case .local(let image) = load else {
            return XCTFail("无扩展名的合法 PNG 应走本地加载，得到 \(load)")
        }
        XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
    }

    func testAnimatedGIFLoadsDownsampledFirstFrame() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gif = fixture.rootURL.appendingPathComponent("docs/images/animated.gif")
        try FileManager.default.copyItem(at: policyFixtureURL("animated.gif"), to: gif)

        let defaultLoad = PreviewImageProvider.classify(
            url: gif,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL
        )
        guard case .local(let defaultImage) = defaultLoad else {
            return XCTFail("合法 GIF 应走本地加载，得到 \(defaultLoad)")
        }
        XCTAssertEqual(defaultImage.size, NSSize(width: 32, height: 16))

        let cappedLoad = PreviewImageProvider.classify(
            url: gif,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            maxPixelSize: 16
        )
        guard case .local(let cappedImage) = cappedLoad else {
            return XCTFail("合法 GIF 降采样应走本地加载，得到 \(cappedLoad)")
        }
        XCTAssertEqual(cappedImage.size, NSSize(width: 16, height: 8))
    }

    func testLargeImageDownsamplesToMaxPixelSize() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let large = fixture.rootURL.appendingPathComponent("docs/images/large.png")
        try writePNG(to: large, width: 64, height: 32)

        let load = PreviewImageProvider.classify(
            url: large,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            maxPixelSize: 16
        )

        guard case .local(let image) = load else {
            return XCTFail("合法大图降采样后应走本地加载，得到 \(load)")
        }
        XCTAssertEqual(image.size, NSSize(width: 16, height: 8))
    }

    func testRouteAvoidsDiskAccessForNonCandidatesAndSVG() {
        let root = URL(fileURLWithPath: "/nonexistent/root", isDirectory: true)
        let doc = root.appendingPathComponent("docs/note.md")
        let localPNG = root.appendingPathComponent("docs/images/pic.png")
        let localSVG = root.appendingPathComponent("docs/images/vector.svg")
        let httpsURL = URL(string: "https://example.com/pic.png")!
        let httpURL = URL(string: "http://example.com/pic.png")!
        let ftpURL = URL(string: "ftp://example.com/pic.png")!

        XCTAssertEqual(
            PreviewImageProvider.route(url: nil, documentURL: doc, rootURL: root),
            .placeholder(name: nil)
        )
        XCTAssertEqual(
            PreviewImageProvider.route(url: ftpURL, documentURL: doc, rootURL: root),
            .placeholder(name: "pic.png")
        )
        XCTAssertEqual(
            PreviewImageProvider.route(url: httpsURL, documentURL: nil, rootURL: nil),
            .placeholder(name: "pic.png")
        )
        XCTAssertEqual(
            PreviewImageProvider.route(
                url: httpsURL,
                documentURL: nil,
                rootURL: nil,
                allowRemoteImages: true
            ),
            .remote(httpsURL)
        )
        XCTAssertEqual(
            PreviewImageProvider.route(
                url: httpURL,
                documentURL: doc,
                rootURL: root,
                allowRemoteImages: true
            ),
            .placeholder(name: "pic.png")
        )
        XCTAssertEqual(
            PreviewImageProvider.route(url: localPNG, documentURL: nil, rootURL: nil),
            .placeholder(name: "pic.png")
        )
        XCTAssertEqual(
            PreviewImageProvider.route(url: localSVG, documentURL: doc, rootURL: root),
            .placeholder(name: "vector.svg")
        )
        XCTAssertEqual(
            PreviewImageProvider.route(url: localPNG, documentURL: doc, rootURL: root),
            .localCandidate(url: localPNG, documentURL: doc, rootURL: root)
        )
    }

    func testAsyncLoadValidFileAndDownsampledPNG() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let cache = PreviewImageCache()

        let smallLoad = await PreviewImageProvider.loadAsync(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let smallImage) = smallLoad else {
            return XCTFail("有效本地图片异步加载应返回 .local，得到 \(smallLoad)")
        }
        XCTAssertEqual(smallImage.size, NSSize(width: 2, height: 2))

        let large = fixture.rootURL.appendingPathComponent("docs/images/large-async.png")
        try writePNG(to: large, width: 64, height: 32)
        let downsampledLoad = await PreviewImageProvider.loadAsync(
            url: large,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            maxPixelSize: 16,
            cache: cache
        )
        guard case .local(let downsampledImage) = downsampledLoad else {
            return XCTFail("大图异步降采样应返回 .local，得到 \(downsampledLoad)")
        }
        XCTAssertEqual(downsampledImage.size, NSSize(width: 16, height: 8))
    }

    func testAsyncLoadCacheHitResetAndModificationInvalidation() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let cache = PreviewImageCache()

        let firstLoad = await PreviewImageProvider.loadLocalAsync(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let firstImage) = firstLoad else {
            return XCTFail("首次异步加载应返回 .local，得到 \(firstLoad)")
        }

        let secondLoad = await PreviewImageProvider.loadLocalAsync(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let secondImage) = secondLoad else {
            return XCTFail("缓存命中应返回 .local，得到 \(secondLoad)")
        }
        XCTAssertTrue(firstImage === secondImage)

        cache.removeAll()
        let reloadedLoad = await PreviewImageProvider.loadLocalAsync(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let reloadedImage) = reloadedLoad else {
            return XCTFail("清空缓存后重新加载应返回 .local，得到 \(reloadedLoad)")
        }
        XCTAssertFalse(firstImage === reloadedImage)

        try writePNG(to: fixture.insideImageURL, width: 12, height: 6)
        let updatedDate = Date().addingTimeInterval(10)
        try FileManager.default.setAttributes(
            [.modificationDate: updatedDate],
            ofItemAtPath: fixture.insideImageURL.path
        )
        let modifiedLoad = await PreviewImageProvider.loadLocalAsync(
            url: fixture.insideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let modifiedImage) = modifiedLoad else {
            return XCTFail("文件修改时间变化后应重新解码，得到 \(modifiedLoad)")
        }
        XCTAssertEqual(modifiedImage.size, NSSize(width: 12, height: 6))
    }

    func testAsyncLoadRespectsTaskCancellation() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let cache = PreviewImageCache()

        let task = Task { () -> PreviewImageProvider.ImageLoad in
            while !Task.isCancelled {
                await Task.yield()
            }
            return await PreviewImageProvider.loadLocalAsync(
                url: fixture.insideImageURL,
                documentURL: fixture.documentURL,
                rootURL: fixture.rootURL,
                cache: cache
            )
        }
        task.cancel()
        let result = await task.value

        guard case .placeholder(let name) = result else {
            return XCTFail("已取消的异步加载不应返回解码图片，得到 \(result)")
        }
        XCTAssertEqual(name, "pic.png")

        let resolved = fixture.insideImageURL.resolvingSymlinksInPath().standardizedFileURL
        let modDate = (try? resolved.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = PreviewImageCache.cacheKey(
            url: resolved,
            modificationDate: modDate,
            maxPixelSize: PreviewImageProvider.defaultMaxPixelSize
        )
        XCTAssertNil(cache.image(forKey: key))
    }

    func testAsyncLoadRootEscapesSymlinksSVGCorruptAndRemote() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let cache = PreviewImageCache()

        let escaped = await PreviewImageProvider.loadAsync(
            url: fixture.outsideImageURL,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let escapedName) = escaped else {
            return XCTFail("越界路径异步加载应走占位，得到 \(escaped)")
        }
        XCTAssertEqual(escapedName, "outside.png")

        let escapeLink = fixture.rootURL.appendingPathComponent("docs/images/escape-link.png")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: fixture.outsideImageURL)
        let escapeLinkLoad = await PreviewImageProvider.loadAsync(
            url: escapeLink,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let escapeLinkName) = escapeLinkLoad else {
            return XCTFail("指向根外文件的符号链接应走占位，得到 \(escapeLinkLoad)")
        }
        XCTAssertEqual(escapeLinkName, "escape-link.png")

        let insideLink = fixture.rootURL.appendingPathComponent("docs/images/inside-link.png")
        try FileManager.default.createSymbolicLink(at: insideLink, withDestinationURL: fixture.insideImageURL)
        let insideLinkLoad = await PreviewImageProvider.loadAsync(
            url: insideLink,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .local(let insideLinkImage) = insideLinkLoad else {
            return XCTFail("根内合法符号链接应异步加载成功，得到 \(insideLinkLoad)")
        }
        XCTAssertEqual(insideLinkImage.size, NSSize(width: 2, height: 2))

        let svg = fixture.rootURL.appendingPathComponent("docs/images/vector.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"/>".utf8).write(to: svg)
        let svgLoad = await PreviewImageProvider.loadAsync(
            url: svg,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let svgName) = svgLoad else {
            return XCTFail("本地 SVG 异步加载应走占位，得到 \(svgLoad)")
        }
        XCTAssertEqual(svgName, "vector.svg")

        let svgLink = fixture.rootURL.appendingPathComponent("docs/images/svg-link.png")
        try FileManager.default.createSymbolicLink(at: svgLink, withDestinationURL: svg)
        let svgLinkLoad = await PreviewImageProvider.loadAsync(
            url: svgLink,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let svgLinkName) = svgLinkLoad else {
            return XCTFail("指向 SVG 的符号链接异步加载应走占位，得到 \(svgLinkLoad)")
        }
        XCTAssertEqual(svgLinkName, "svg-link.png")

        let corrupt = fixture.rootURL.appendingPathComponent("docs/images/corrupt.png")
        try Data("not an image".utf8).write(to: corrupt)
        let corruptLoad = await PreviewImageProvider.loadAsync(
            url: corrupt,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let corruptName) = corruptLoad else {
            return XCTFail("损坏文件异步加载应走占位，得到 \(corruptLoad)")
        }
        XCTAssertEqual(corruptName, "corrupt.png")

        let remote = URL(string: "https://example.com/pic.png")!
        let gatedRemoteLoad = await PreviewImageProvider.loadAsync(
            url: remote,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )
        guard case .placeholder(let gatedRemoteName) = gatedRemoteLoad else {
            return XCTFail("未开启远程图片加载时异步加载应走占位，得到 \(gatedRemoteLoad)")
        }
        XCTAssertEqual(gatedRemoteName, "pic.png")

        let remoteLoad = await PreviewImageProvider.loadAsync(
            url: remote,
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            allowRemoteImages: true,
            cache: cache
        )
        guard case .remote(let remoteURL) = remoteLoad else {
            return XCTFail("开启远程图片加载后公开远程 URL 异步加载应走网络分支，得到 \(remoteLoad)")
        }
        XCTAssertEqual(remoteURL, remote)
    }

    @MainActor
    func testBenchmarkTwenty4000x3000LocalPNGsBeforeAndAfter() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let imageCount = 20
        let pngData = try makePNGData(width: 4000, height: 3000)
        var imageURLs: [URL] = []
        imageURLs.reserveCapacity(imageCount)
        for index in 0..<imageCount {
            let fileURL = fixture.rootURL.appendingPathComponent(String(format: "docs/images/bench-%02d.png", index))
            try pngData.write(to: fileURL)
            imageURLs.append(fileURL)
        }

        let beforeStart = CFAbsoluteTimeGetCurrent()
        var beforeDecodedBytes = 0
        for url in imageURLs {
            autoreleasepool {
                guard case .loadable(let fileURL) = ImagePathResolver.resolve(
                    url.absoluteString,
                    documentURL: fixture.documentURL,
                    rootURL: fixture.rootURL
                ),
                      let image = NSImage(contentsOf: fileURL),
                      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                else {
                    XCTFail("基线全尺寸解码失败：\(url.lastPathComponent)")
                    return
                }
                beforeDecodedBytes += cgImage.bytesPerRow * cgImage.height
            }
        }
        let beforeMainThreadSeconds = CFAbsoluteTimeGetCurrent() - beforeStart

        let cache = PreviewImageCache()
        let provider = PreviewImageProvider(
            documentURL: fixture.documentURL,
            rootURL: fixture.rootURL,
            cache: cache
        )

        let afterStart = CFAbsoluteTimeGetCurrent()
        for url in imageURLs {
            _ = provider.makeImage(url: url)
        }
        let afterMainThreadSeconds = CFAbsoluteTimeGetCurrent() - afterStart

        var afterDecodedBytes = 0
        for url in imageURLs {
            let load = await PreviewImageProvider.loadLocalAsync(
                url: url,
                documentURL: fixture.documentURL,
                rootURL: fixture.rootURL,
                cache: cache
            )
            guard case .local(let image) = load else {
                return XCTFail("异步降采样解码失败：\(url.lastPathComponent)")
            }
            XCTAssertLessThanOrEqual(
                max(image.size.width, image.size.height),
                CGFloat(PreviewImageProvider.defaultMaxPixelSize)
            )
            afterDecodedBytes += Int(image.size.width.rounded(.up)) * Int(image.size.height.rounded(.up)) * 4
        }

        XCTAssertLessThan(afterMainThreadSeconds, beforeMainThreadSeconds)
        XCTAssertLessThan(afterDecodedBytes, beforeDecodedBytes)
        XCTAssertEqual(cache.totalCostLimit, PreviewImageCache.defaultTotalCostLimit)
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        return try XCTUnwrap(rep?.representation(using: .png, properties: [:]))
    }

    private func policyFixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/\(name)")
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
    private func writePNG(to url: URL, width: Int = 2, height: Int = 2) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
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

    private func writeTIFF(to url: URL) throws {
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
        let data = try XCTUnwrap(rep?.representation(using: .tiff, properties: [:]))
        try data.write(to: url)
    }
}
