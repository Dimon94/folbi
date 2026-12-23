import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Folbi

final class ImagePanelTests: XCTestCase {
    @MainActor
    func testBrandSkinUsesCreamSurfaceAroundImage() throws {
        let surfaceTheme = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light
        )
        let image = ImagePanel(url: fixtureURL("png-no-extension"))
            .environment(\.surfaceTheme, surfaceTheme)

        try assertRenderedBackground(of: image, equals: BrandPalette.surface, "图片面板")
    }

    func testDisplayableImageDownsamplesWithoutUpscaling() {
        // 16×16 PNG，maxPixelSize=512：不得放大，产出停在原始像素尺寸。
        guard case .image(_, let pixelSize) = ImagePanel.load(url: fixtureURL("png-no-extension"), maxPixelSize: 512) else {
            return XCTFail("白名单图片应解码为可显示图片")
        }
        XCTAssertEqual(pixelSize, CGSize(width: 16, height: 16))
    }

    func testGIFRoutesToAnimatedContentBySniffingNotExtension() {
        // animated.gif：32×16 三帧；gif.txt：GIF 内容 + 文本扩展名。两者都按内容路由到动画分支，
        // 并携带原始帧像素尺寸（非方形尺寸同时锁定宽高不互换）。
        let cases: [(String, CGSize)] = [
            ("animated.gif", CGSize(width: 32, height: 16)),
            ("gif.txt", CGSize(width: 16, height: 16)),
        ]
        for (name, expected) in cases {
            guard case .gif(_, let pixelSize) = ImagePanel.load(url: fixtureURL(name), maxPixelSize: 512) else {
                return XCTFail("\(name) 应按内容路由到动画内容分支")
            }
            XCTAssertEqual(pixelSize, expected, name)
        }
    }

    func testAnimatedContentImageCarriesAllFrames() {
        // NSImageView 依赖 NSBitmapImageRep 持有的全部帧播放；只带首帧的 NSImage 会让动图看似损坏。
        guard case .gif(let image, _) = ImagePanel.load(url: fixtureURL("animated.gif"), maxPixelSize: 512) else {
            return XCTFail("GIF 应路由到动画内容分支")
        }
        let rep = image.representations.first as? NSBitmapImageRep
        XCTAssertEqual(
            rep?.value(forProperty: NSBitmapImageRep.PropertyKey.frameCount) as? Int,
            3,
            "动画内容必须携带全部帧"
        )
    }

    func testOverLimitImageReportsPixelLimit() {
        guard case .exceedsPixelLimit = ImagePanel.load(url: fixtureURL("over-limit.png"), maxPixelSize: 512) else {
            return XCTFail("超 1 亿像素应走超限占位")
        }
    }

    func testOverLimitMultiFrameGIFReportsPixelLimit() {
        for name in ["over-pixel-limit.gif", "over-frame-limit.gif"] {
            guard case .exceedsPixelLimit = ImagePanel.load(url: fixtureURL(name), maxPixelSize: 512) else {
                return XCTFail("\(name) 应走超限占位")
            }
        }
    }

    func testNonImageContentReportsDecodeFailure() {
        // 内容为文本，扩展名为图片：二次读头不符即占位，不上屏。
        guard case .decodeFailed = ImagePanel.load(url: fixtureURL("notes.webp"), maxPixelSize: 512) else {
            return XCTFail("非图片内容应走解码失败占位")
        }
    }

    func testQuantizedPixelSizeClampsAndRoundsUpTo128Buckets() {
        XCTAssertEqual(ImagePanel.quantizedPixelSize(-50), 128)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(0), 128)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(1), 128)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(127), 128)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(128), 128)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(129), 256)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(500), 512)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(512), 512)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(513), 640)
        XCTAssertEqual(ImagePanel.quantizedPixelSize(700), 768)
    }

    func testInspectSingleOpenParityAcrossStaticGIFOverLimitAndNonImage() {
        let pngURL = fixtureURL("png-no-extension")
        if case .displayable(_, let typeIdentifier, let pixelSize) = ImageOpenPolicy.inspect(pngURL) {
            XCTAssertEqual(typeIdentifier, UTType.png.identifier)
            XCTAssertEqual(pixelSize, CGSize(width: 16, height: 16))
        } else {
            XCTFail("PNG 应返回 displayable")
        }
        XCTAssertEqual(ImageOpenPolicy.evaluate(pngURL), .displayable)

        let gifURL = fixtureURL("animated.gif")
        if case .displayable(_, let typeIdentifier, let pixelSize) = ImageOpenPolicy.inspect(gifURL) {
            XCTAssertEqual(typeIdentifier, UTType.gif.identifier)
            XCTAssertEqual(pixelSize, CGSize(width: 32, height: 16))
        } else {
            XCTFail("GIF 应返回 displayable")
        }
        XCTAssertEqual(ImageOpenPolicy.evaluate(gifURL), .displayable)

        for name in ["over-limit.png", "over-pixel-limit.gif", "over-frame-limit.gif"] {
            let url = fixtureURL(name)
            guard case .exceedsPixelLimit = ImageOpenPolicy.inspect(url) else {
                return XCTFail("\(name) 应返回 exceedsPixelLimit")
            }
            XCTAssertEqual(ImageOpenPolicy.evaluate(url), .exceedsPixelLimit)
        }

        for name in ["notes.webp", "vector.png"] {
            let url = fixtureURL(name)
            guard case .notImage = ImageOpenPolicy.inspect(url) else {
                return XCTFail("\(name) 应返回 notImage")
            }
            XCTAssertEqual(ImageOpenPolicy.evaluate(url), .notImage)
        }
    }

    func testResizeReloadPolicySkipsNonStaticAndDebouncesOnlyDisplayedStaticImage() {
        let pathA = "/tmp/a.png"
        let pathB = "/tmp/b.png"
        let dummyImage = NSImage(size: NSSize(width: 16, height: 16))

        XCTAssertTrue(ImagePanel.shouldReload(currentContent: .loading, loadedPath: nil, targetPath: pathA))
        XCTAssertNil(ImagePanel.reloadDelay(currentContent: .loading, loadedPath: nil, targetPath: pathA))

        XCTAssertTrue(ImagePanel.shouldReload(currentContent: .image(dummyImage, pixelSize: CGSize(width: 16, height: 16)), loadedPath: pathA, targetPath: pathA))
        XCTAssertEqual(
            ImagePanel.reloadDelay(currentContent: .image(dummyImage, pixelSize: CGSize(width: 16, height: 16)), loadedPath: pathA, targetPath: pathA),
            ImagePanel.resizeDebounceDuration
        )

        XCTAssertTrue(ImagePanel.shouldReload(currentContent: .image(dummyImage, pixelSize: CGSize(width: 16, height: 16)), loadedPath: pathA, targetPath: pathB))
        XCTAssertNil(ImagePanel.reloadDelay(currentContent: .image(dummyImage, pixelSize: CGSize(width: 16, height: 16)), loadedPath: pathA, targetPath: pathB))

        let nonStaticStates: [ImagePanel.Content] = [
            .gif(dummyImage, pixelSize: CGSize(width: 32, height: 16)),
            .exceedsPixelLimit,
            .decodeFailed,
        ]
        for state in nonStaticStates {
            XCTAssertFalse(ImagePanel.shouldReload(currentContent: state, loadedPath: pathA, targetPath: pathA))
            XCTAssertNil(ImagePanel.reloadDelay(currentContent: state, loadedPath: pathA, targetPath: pathA))
            XCTAssertTrue(ImagePanel.shouldReload(currentContent: state, loadedPath: pathA, targetPath: pathB))
            XCTAssertNil(ImagePanel.reloadDelay(currentContent: state, loadedPath: pathA, targetPath: pathB))
        }
    }

    @MainActor
    func testLoadAsyncRunsOffMainActorAndDropsCancelledResults() async throws {
        let url = fixtureURL("png-no-extension")
        let started = AsyncImageTestSignal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let ranOnMainThread = LockedBox<Bool?>(nil)

        let task = Task { @MainActor in
            await ImagePanel.loadAsync(url: url, maxPixelSize: 512) { url, maxPixelSize in
                ranOnMainThread.withLock { $0 = Thread.isMainThread }
                started.signal()
                _ = release.wait(timeout: .now() + 10)
                return ImagePanel.load(url: url, maxPixelSize: maxPixelSize)
            }
        }

        await started.wait()

        XCTAssertEqual(ranOnMainThread.value, false)

        task.cancel()
        release.signal()
        let cancelledResult = await task.value
        XCTAssertNil(cancelledResult)

        let decodeCount = LockedBox(0)
        let debouncedTask = Task { @MainActor in
            await ImagePanel.loadAsync(
                url: url,
                maxPixelSize: 512,
                debounce: .milliseconds(200)
            ) { url, maxPixelSize in
                decodeCount.withLock { $0 += 1 }
                return ImagePanel.load(url: url, maxPixelSize: maxPixelSize)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        debouncedTask.cancel()
        let debouncedResult = await debouncedTask.value
        XCTAssertNil(debouncedResult)
        XCTAssertEqual(decodeCount.value, 0)
    }

    @MainActor
    func testResizeBurstCoalescesToSingleDecode() async throws {
        let url = fixtureURL("png-no-extension")
        let decodedBuckets = LockedBox<[Int]>([])
        var lastBucket: Int?
        var activeTask: Task<ImagePanel.Content?, Never>?

        for rawSize in stride(from: 500, through: 700, by: 10) {
            let bucket = ImagePanel.quantizedPixelSize(rawSize)
            guard bucket != lastBucket else { continue }
            lastBucket = bucket
            activeTask?.cancel()
            activeTask = Task { @MainActor in
                await ImagePanel.loadAsync(
                    url: url,
                    maxPixelSize: bucket,
                    debounce: ImagePanel.resizeDebounceDuration
                ) { url, maxPixelSize in
                    decodedBuckets.withLock { $0.append(maxPixelSize) }
                    return ImagePanel.load(url: url, maxPixelSize: maxPixelSize)
                }
            }
        }

        let finalTask = try XCTUnwrap(activeTask)
        let finalResult = await finalTask.value
        guard case .image(_, let pixelSize) = finalResult else {
            return XCTFail("最终缩放步应产出可显示静态图")
        }
        XCTAssertEqual(pixelSize, CGSize(width: 16, height: 16))
        XCTAssertEqual(decodedBuckets.value, [768])
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImageOpenPolicy/\(name)")
    }

    @MainActor
    private func assertRenderedBackground<Content: View>(
        of content: Content,
        equals expected: Color,
        _ name: String
    ) throws {
        let renderer = ImageRenderer(content: content.frame(width: 200, height: 200))
        let image = try XCTUnwrap(renderer.nsImage)
        let data = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        let actualColor = try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)?.usingColorSpace(.sRGB))
        let expectedColor = try XCTUnwrap(NSColor(expected).usingColorSpace(.sRGB))

        XCTAssertEqual(actualColor.redComponent, expectedColor.redComponent, accuracy: 0.02, name)
        XCTAssertEqual(actualColor.greenComponent, expectedColor.greenComponent, accuracy: 0.02, name)
        XCTAssertEqual(actualColor.blueComponent, expectedColor.blueComponent, accuracy: 0.02, name)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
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

private final class AsyncImageTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        let toResume: CheckedContinuation<Void, Never>? = withLock {
            signaled = true
            let pending = continuation
            continuation = nil
            return pending
        }
        toResume?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let shouldResumeImmediately: Bool = withLock {
                if signaled {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
