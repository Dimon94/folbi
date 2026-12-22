import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Folbi

final class LiveMarkdownPreviewTests: XCTestCase {
    func testReconcilePreservesUnchangedPrefixAndSuffixChunkIDsOnSingleChunkEdit() {
        let initialTexts = (0..<10).map { "Chunk \($0)\n\n" }
        let initial = MarkdownChunkReconciler.reconcile(previous: [], nextTexts: initialTexts)
        XCTAssertEqual(initial.count, 10)
        XCTAssertEqual(Set(initial.map(\.id)).count, 10)

        var updatedTexts = initialTexts
        updatedTexts[4] = "Chunk 4 edited\n\n"

        let reconciled = MarkdownChunkReconciler.reconcile(previous: initial, nextTexts: updatedTexts)
        XCTAssertEqual(reconciled.count, 10)
        XCTAssertEqual(reconciled.map(\.text), updatedTexts)

        for index in 0..<10 where index != 4 {
            XCTAssertEqual(reconciled[index].id, initial[index].id)
        }
        XCTAssertNotEqual(reconciled[4].id, initial[4].id)
        XCTAssertEqual(Set(reconciled.map(\.id)).count, 10)
    }

    func testReconcilePreservesIdenticalInnerChunksByOccurrenceWithoutDuplicateIDs() {
        let initial = MarkdownChunkReconciler.reconcile(
            previous: [],
            nextTexts: ["Head\n\n", "Same\n\n", "Mid1\n\n", "Same\n\n", "Tail\n\n"]
        )

        let updatedTexts = ["Head edited\n\n", "Same\n\n", "Mid1 edited\n\n", "Same\n\n", "Same\n\n", "Tail edited\n\n"]
        let reconciled = MarkdownChunkReconciler.reconcile(previous: initial, nextTexts: updatedTexts)

        XCTAssertEqual(reconciled.count, updatedTexts.count)
        XCTAssertEqual(reconciled.map(\.text), updatedTexts)
        XCTAssertNotEqual(reconciled[0].id, initial[0].id)
        XCTAssertEqual(reconciled[1].id, initial[1].id)
        XCTAssertNotEqual(reconciled[2].id, initial[2].id)
        XCTAssertEqual(reconciled[3].id, initial[3].id)
        XCTAssertNotEqual(reconciled[4].id, initial[1].id)
        XCTAssertNotEqual(reconciled[4].id, initial[3].id)
        XCTAssertNotEqual(reconciled[5].id, initial[4].id)
        XCTAssertEqual(Set(reconciled.map(\.id)).count, reconciled.count)
    }

    func testReconcileHandlesInsertionDeletionAndEmptyTransitions() {
        let initial = MarkdownChunkReconciler.reconcile(
            previous: [],
            nextTexts: ["A\n\n", "B\n\n", "C\n\n"]
        )

        let inserted = MarkdownChunkReconciler.reconcile(
            previous: initial,
            nextTexts: ["A\n\n", "B\n\n", "Inserted\n\n", "C\n\n"]
        )
        XCTAssertEqual(inserted[0].id, initial[0].id)
        XCTAssertEqual(inserted[1].id, initial[1].id)
        XCTAssertEqual(inserted[3].id, initial[2].id)
        XCTAssertEqual(Set(inserted.map(\.id)).count, 4)

        let deleted = MarkdownChunkReconciler.reconcile(
            previous: inserted,
            nextTexts: ["A\n\n", "C\n\n"]
        )
        XCTAssertEqual(deleted.count, 2)
        XCTAssertEqual(deleted[0].id, initial[0].id)
        XCTAssertEqual(deleted[1].id, initial[2].id)

        let emptied = MarkdownChunkReconciler.reconcile(previous: deleted, nextTexts: [])
        XCTAssertTrue(emptied.isEmpty)
    }

    func testMarkdownChunkRowViewEquatableTracksAllRenderInputs() {
        let docA = URL(fileURLWithPath: "/tmp/a.md")
        let docB = URL(fileURLWithPath: "/tmp/b.md")
        let rootA = URL(fileURLWithPath: "/tmp")
        let rootB = URL(fileURLWithPath: "/var/tmp")
        let cacheA = PreviewImageCache()
        let cacheB = PreviewImageCache()
        let lightTokens = SurfaceTheme.resolve(
            appearanceMode: .system,
            selectedTheme: .default,
            colorScheme: .light
        ).markdown
        let creamTokens = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light
        ).markdown

        let base = MarkdownChunkRowView(
            text: "# Title",
            themeTokens: lightTokens,
            documentURL: docA,
            rootURL: rootA,
            allowRemoteImages: false,
            imageCache: cacheA
        )
        let identical = MarkdownChunkRowView(
            text: "# Title",
            themeTokens: lightTokens,
            documentURL: docA,
            rootURL: rootA,
            allowRemoteImages: false,
            imageCache: cacheA
        )
        XCTAssertEqual(base, identical)

        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Changed",
                themeTokens: lightTokens,
                documentURL: docA,
                rootURL: rootA,
                allowRemoteImages: false,
                imageCache: cacheA
            )
        )
        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Title",
                themeTokens: creamTokens,
                documentURL: docA,
                rootURL: rootA,
                allowRemoteImages: false,
                imageCache: cacheA
            )
        )
        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Title",
                themeTokens: lightTokens,
                documentURL: docB,
                rootURL: rootA,
                allowRemoteImages: false,
                imageCache: cacheA
            )
        )
        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Title",
                themeTokens: lightTokens,
                documentURL: docA,
                rootURL: rootB,
                allowRemoteImages: false,
                imageCache: cacheA
            )
        )
        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Title",
                themeTokens: lightTokens,
                documentURL: docA,
                rootURL: rootA,
                allowRemoteImages: true,
                imageCache: cacheA
            )
        )
        XCTAssertNotEqual(
            base,
            MarkdownChunkRowView(
                text: "# Title",
                themeTokens: lightTokens,
                documentURL: docA,
                rootURL: rootA,
                allowRemoteImages: false,
                imageCache: cacheB
            )
        )
    }

    @MainActor
    func testRapidTabTextBurstCoalescesIntoSingleChunkingRun() async throws {
        let docURL = URL(fileURLWithPath: "/tmp/burst.md")
        let tab = WorkspaceTab(content: .document(docURL))
        tab.text = "Initial\n\nBody"

        let chunkCount = TestLockedBox(0)
        let renderer = MarkdownPreviewRenderer { source in
            chunkCount.withLock { $0 += 1 }
            return FenceAwareChunker.split(source)
        }
        renderer.updateContext(documentURL: docURL, rootURL: docURL.deletingLastPathComponent())

        let controller = LiveMarkdownPreviewController(
            initialText: tab.text,
            debounceDuration: .milliseconds(160)
        ) { delivered in
            renderer.render(text: delivered)
        }

        controller.bind(tab: tab, documentURL: docURL)
        await renderer.waitForCurrentRender()
        XCTAssertEqual(chunkCount.value, 1)

        for keystroke in 1...50 {
            tab.text = "Initial\n\nBody edit \(keystroke)"
        }

        XCTAssertEqual(controller.renderedText, "Initial\n\nBody")
        XCTAssertEqual(chunkCount.value, 1)

        await controller.waitForPendingDebounce()
        await renderer.waitForCurrentRender()

        XCTAssertEqual(controller.renderedText, "Initial\n\nBody edit 50")
        XCTAssertEqual(chunkCount.value, 2)
        XCTAssertEqual(renderer.chunks?.map(\.text).joined(), "Initial\n\nBody edit 50")

        controller.cancel()
    }

    @MainActor
    func testInitialBindTabSwitchAndDocumentURLChangeDeliverImmediately() async {
        let urlA = URL(fileURLWithPath: "/tmp/a.md")
        let urlB = URL(fileURLWithPath: "/tmp/b.md")
        let urlARenamed = URL(fileURLWithPath: "/tmp/a-renamed.md")

        let tabA = WorkspaceTab(content: .document(urlA))
        tabA.text = "Doc A"
        let tabB = WorkspaceTab(content: .document(urlB))
        tabB.text = "Doc B"

        var deliveries: [String] = []
        let controller = LiveMarkdownPreviewController(
            initialText: tabA.text,
            debounceDuration: .milliseconds(200)
        ) { delivered in
            deliveries.append(delivered)
        }

        controller.bind(tab: tabA, documentURL: urlA)
        XCTAssertEqual(deliveries, ["Doc A"])
        XCTAssertEqual(controller.renderedText, "Doc A")

        tabA.text = "Doc A pending edit"
        XCTAssertEqual(deliveries, ["Doc A"])

        controller.bind(tab: tabB, documentURL: urlB)
        XCTAssertEqual(deliveries, ["Doc A", "Doc B"])
        XCTAssertEqual(controller.renderedText, "Doc B")

        tabB.text = "Doc B renamed content"
        controller.bind(tab: tabB, documentURL: urlARenamed)
        XCTAssertEqual(deliveries, ["Doc A", "Doc B", "Doc B renamed content"])
        XCTAssertEqual(controller.renderedText, "Doc B renamed content")

        await controller.waitForPendingDebounce()
        XCTAssertEqual(deliveries, ["Doc A", "Doc B", "Doc B renamed content"])

        controller.cancel()
    }

    @MainActor
    func testRendererCancelsInFlightChunkingTaskWhenNewerEditArrives() async {
        let startedFirst = TestAsyncSignal()
        let finishedFirst = TestAsyncSignal()
        let firstObservedCancellation = TestLockedBox(false)
        let invocations = TestLockedBox(0)

        let renderer = MarkdownPreviewRenderer { source in
            let currentCall = invocations.withLock { value -> Int in
                value += 1
                return value
            }
            if currentCall == 1 {
                defer { finishedFirst.signal() }
                startedFirst.signal()
                let deadline = Date().addingTimeInterval(2.0)
                while !Task.isCancelled && Date() < deadline {
                    usleep(1_000)
                }
                firstObservedCancellation.withLock { $0 = Task.isCancelled }
                return FenceAwareChunker.split(source)
            }
            return FenceAwareChunker.split(source)
        }

        renderer.render(text: "First pass content")
        await startedFirst.wait()

        renderer.render(text: "Second pass content")
        await renderer.waitForCurrentRender()
        await finishedFirst.wait()

        XCTAssertTrue(firstObservedCancellation.value)
        XCTAssertEqual(renderer.chunks?.map(\.text), ["Second pass content"])
    }

    func testFenceAwareChunkerAbortsEarlyWhenTaskIsCancelled() async {
        let largeDocument = makeChunkedDocument(chunkCount: 100)
        let task = Task.detached(priority: .userInitiated) { () -> [String] in
            while !Task.isCancelled {
                await Task.yield()
            }
            return FenceAwareChunker.split(largeDocument)
        }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.isEmpty)
    }

    @MainActor
    func testImageCachePersistsAcrossTextEditsRefreshesOnModificationDateAndClearsOnDocumentChange() async throws {
        let baseURL = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let rootURL = baseURL.appendingPathComponent("workspace", isDirectory: true)
        let docsURL = rootURL.appendingPathComponent("docs", isDirectory: true)
        let imagesURL = docsURL.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesURL, withIntermediateDirectories: true)

        let docA = docsURL.appendingPathComponent("a.md")
        let docB = docsURL.appendingPathComponent("b.md")
        let imageURL = imagesURL.appendingPathComponent("diagram.png")
        try Data("# A".utf8).write(to: docA)
        try Data("# B".utf8).write(to: docB)
        try writePNG(to: imageURL, width: 4, height: 4)

        let renderer = MarkdownPreviewRenderer()
        renderer.updateContext(documentURL: docA, rootURL: rootURL)
        renderer.render(text: "# A\n\n![diagram](images/diagram.png)\n")
        await renderer.waitForCurrentRender()

        let firstLoad = await PreviewImageProvider.loadLocalAsync(
            url: imageURL,
            documentURL: docA,
            rootURL: rootURL,
            cache: renderer.imageCache
        )
        guard case .local(let firstImage) = firstLoad else {
            return XCTFail("Expected initial local image load")
        }

        renderer.render(text: "# A edited\n\n![diagram](images/diagram.png)\n")
        await renderer.waitForCurrentRender()

        let afterEditLoad = await PreviewImageProvider.loadLocalAsync(
            url: imageURL,
            documentURL: docA,
            rootURL: rootURL,
            cache: renderer.imageCache
        )
        guard case .local(let cachedImage) = afterEditLoad else {
            return XCTFail("Expected cached local image after text edit")
        }
        XCTAssertTrue(firstImage === cachedImage)

        try writePNG(to: imageURL, width: 10, height: 6)
        let updatedDate = Date().addingTimeInterval(60)
        try FileManager.default.setAttributes(
            [.modificationDate: updatedDate],
            ofItemAtPath: imageURL.path
        )

        let refreshedLoad = await PreviewImageProvider.loadLocalAsync(
            url: imageURL,
            documentURL: docA,
            rootURL: rootURL,
            cache: renderer.imageCache
        )
        guard case .local(let refreshedImage) = refreshedLoad else {
            return XCTFail("Expected refreshed local image after modificationDate change")
        }
        XCTAssertFalse(firstImage === refreshedImage)
        XCTAssertEqual(refreshedImage.size, NSSize(width: 10, height: 6))

        let resolvedImageURL = imageURL.resolvingSymlinksInPath().standardizedFileURL
        let currentModDate = (try? resolvedImageURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let currentCacheKey = PreviewImageCache.cacheKey(
            url: resolvedImageURL,
            modificationDate: currentModDate,
            maxPixelSize: PreviewImageProvider.defaultMaxPixelSize
        )
        XCTAssertNotNil(renderer.imageCache.image(forKey: currentCacheKey))

        renderer.updateContext(documentURL: docB, rootURL: rootURL)
        XCTAssertNil(renderer.imageCache.image(forKey: currentCacheKey))
    }

    @MainActor
    func testBenchmark50RapidEditsOn100ChunkDocumentReducesWorkOverBaseline() async throws {
        let baseURL = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let rootURL = baseURL.appendingPathComponent("bench", isDirectory: true)
        let imagesURL = rootURL.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesURL, withIntermediateDirectories: true)
        let docURL = rootURL.appendingPathComponent("large.md")
        let imageURL = imagesURL.appendingPathComponent("sample.png")
        try writePNG(to: imageURL, width: 8, height: 8)

        let baseDocument = makeChunkedDocument(chunkCount: 100)
        try Data(baseDocument.utf8).write(to: docURL)
        let initialChunks = FenceAwareChunker.split(baseDocument)
        XCTAssertGreaterThanOrEqual(initialChunks.count, 100)

        let resolvedImageURL = imageURL.resolvingSymlinksInPath().standardizedFileURL
        let modDate = (try? resolvedImageURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let imageCacheKey = PreviewImageCache.cacheKey(
            url: resolvedImageURL,
            modificationDate: modDate,
            maxPixelSize: PreviewImageProvider.defaultMaxPixelSize
        )

        let editCount = 50
        let edits: [String] = (1...editCount).map { step in
            var chunks = initialChunks
            chunks[50] = "## Section 50 edit \(step)\n\n" + chunks[50]
            return chunks.joined()
        }

        let baselineCache = PreviewImageCache()
        _ = await PreviewImageProvider.loadLocalAsync(
            url: imageURL,
            documentURL: docURL,
            rootURL: rootURL,
            cache: baselineCache
        )

        var baselineChunks = initialChunks.map { MarkdownRenderChunk(id: UUID(), text: $0) }
        var baselineChunkInvocations = 0
        var baselinePreservedChunkCount = 0
        var baselineCacheHits = 0
        var baselineCacheLookups = 0

        let baselineCPUStart = currentProcessCPUTime()
        for editedText in edits {
            baselineCache.removeAll()
            baselineChunkInvocations += 1
            let split = FenceAwareChunker.split(editedText)
            let next = split.map { MarkdownRenderChunk(id: UUID(), text: $0) }
            let previousIDs = Set(baselineChunks.map(\.id))
            baselinePreservedChunkCount += next.filter { previousIDs.contains($0.id) }.count
            baselineChunks = next

            baselineCacheLookups += 1
            if baselineCache.image(forKey: imageCacheKey) != nil {
                baselineCacheHits += 1
            } else {
                _ = await PreviewImageProvider.loadLocalAsync(
                    url: imageURL,
                    documentURL: docURL,
                    rootURL: rootURL,
                    cache: baselineCache
                )
            }
        }
        let baselineCPUElapsed = currentProcessCPUTime() - baselineCPUStart

        let optimizedChunkInvocations = TestLockedBox(0)
        let renderer = MarkdownPreviewRenderer { source in
            optimizedChunkInvocations.withLock { $0 += 1 }
            return FenceAwareChunker.split(source)
        }
        renderer.updateContext(documentURL: docURL, rootURL: rootURL)

        let tab = WorkspaceTab(content: .document(docURL))
        tab.text = baseDocument

        let controller = LiveMarkdownPreviewController(
            initialText: tab.text,
            debounceDuration: .milliseconds(160)
        ) { delivered in
            renderer.render(text: delivered)
        }

        controller.bind(tab: tab, documentURL: docURL)
        await renderer.waitForCurrentRender()
        let beforeBurstChunks = try XCTUnwrap(renderer.chunks)
        let initialInvocations = optimizedChunkInvocations.value
        XCTAssertEqual(initialInvocations, 1)

        _ = await PreviewImageProvider.loadLocalAsync(
            url: imageURL,
            documentURL: docURL,
            rootURL: rootURL,
            cache: renderer.imageCache
        )

        var optimizedCacheHits = 0
        var optimizedCacheLookups = 0
        let optimizedCPUStart = currentProcessCPUTime()
        for editedText in edits {
            tab.text = editedText
        }
        await controller.waitForPendingDebounce()
        await renderer.waitForCurrentRender()

        optimizedCacheLookups += 1
        if renderer.imageCache.image(forKey: imageCacheKey) != nil {
            optimizedCacheHits += 1
        }
        let optimizedCPUElapsed = currentProcessCPUTime() - optimizedCPUStart

        let afterBurstChunks = try XCTUnwrap(renderer.chunks)
        let burstChunkInvocations = optimizedChunkInvocations.value - initialInvocations
        let beforeBurstIDs = Set(beforeBurstChunks.map(\.id))
        let optimizedPreservedChunkCount = afterBurstChunks.filter { beforeBurstIDs.contains($0.id) }.count

        XCTAssertEqual(baselineChunkInvocations, editCount)
        XCTAssertEqual(burstChunkInvocations, 1)
        XCTAssertEqual(baselinePreservedChunkCount, 0)
        XCTAssertGreaterThanOrEqual(optimizedPreservedChunkCount, beforeBurstChunks.count - 1)
        XCTAssertEqual(baselineCacheHits, 0)
        XCTAssertEqual(baselineCacheLookups, editCount)
        XCTAssertEqual(optimizedCacheHits, optimizedCacheLookups)
        XCTAssertGreaterThan(baselineCPUElapsed, 0)
        XCTAssertLessThan(optimizedCPUElapsed, baselineCPUElapsed * 0.2)

        controller.cancel()
    }

    private func currentProcessCPUTime() -> TimeInterval {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = TimeInterval(usage.ru_utime.tv_sec) + TimeInterval(usage.ru_utime.tv_usec) / 1_000_000
        let system = TimeInterval(usage.ru_stime.tv_sec) + TimeInterval(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    private func makeChunkedDocument(chunkCount: Int) -> String {
        let paragraph = String(repeating: "Markdown content for live preview benchmark. ", count: 190)
        var sections: [String] = []
        sections.reserveCapacity(chunkCount)
        for index in 0..<chunkCount {
            sections.append("## Section \(index)\n\n\(paragraph)\n\n")
        }
        return sections.joined()
    }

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
}

private final class TestLockedBox<Value>: @unchecked Sendable {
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

    @discardableResult
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private final class TestAsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        let pending: CheckedContinuation<Void, Never>? = withLock {
            signaled = true
            let next = continuation
            continuation = nil
            return next
        }
        pending?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let shouldResume: Bool = withLock {
                if signaled {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }

    private func withLock<Result>(_ body: () -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
