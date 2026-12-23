import Foundation
import XCTest
@testable import Folbi

@MainActor
final class QuickOpenAndIndexTests: XCTestCase {
    func testFuzzyScoringRanksExactPrefixBoundaryAndRecency() throws {
        let root = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let exact = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/Editor.swift"),
            rootURL: root,
            relativePath: "Sources/Editor.swift",
            fileSize: 120
        )
        let prefix = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/EditorPane.swift"),
            rootURL: root,
            relativePath: "Sources/EditorPane.swift",
            fileSize: 120
        )
        let subsequence = IndexedWorkspaceFile(
            url: root.appendingPathComponent("Sources/ExtendedDirectoryOrder.swift"),
            rootURL: root,
            relativePath: "Sources/ExtendedDirectoryOrder.swift",
            fileSize: 120
        )
        let unrelated = IndexedWorkspaceFile(
            url: root.appendingPathComponent("README.md"),
            rootURL: root,
            relativePath: "README.md",
            fileSize: 80
        )

        let results = QuickOpenMatcher.rank(
            query: "Editor.swift",
            files: [unrelated, subsequence, prefix, exact]
        )

        XCTAssertEqual(results.first?.file, exact)
        XCTAssertFalse(results.contains(where: { $0.file == unrelated }))

        let emptyQueryWithRecency = QuickOpenMatcher.rank(
            query: "",
            files: [exact, prefix, subsequence, unrelated],
            recentFileURLs: [unrelated.url, prefix.url]
        )
        XCTAssertEqual(emptyQueryWithRecency.prefix(2).map(\.file), [unrelated, prefix])

        let fuzzyWithRecency = QuickOpenMatcher.rank(
            query: "edp",
            files: [exact, prefix, subsequence],
            recentFileURLs: [prefix.url]
        )
        XCTAssertEqual(fuzzyWithRecency.first?.file, prefix)
    }

    func testIndexSkipsSymlinkLoopsAndGitDirectoryWhileKeepingDotfiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        let githubDir = root.appendingPathComponent(".github", isDirectory: true)
        let nestedDir = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: githubDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: false)

        try Data("ref: refs/heads/main\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
        try Data("*.xcuserstate\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("name: CI\n".utf8).write(to: githubDir.appendingPathComponent("ci.yml"))
        try Data("struct App {}\n".utf8).write(to: nestedDir.appendingPathComponent("App.swift"))

        try FileManager.default.createSymbolicLink(
            at: nestedDir.appendingPathComponent("loopBack"),
            withDestinationURL: root
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("linkedFile.swift"),
            withDestinationURL: nestedDir.appendingPathComponent("App.swift")
        )

        let indexActor = WorkspaceFileIndexActor()
        let indexed = try await indexActor.rebuild(roots: [root])
        let relativePaths = indexed.map(\.relativePath)

        XCTAssertEqual(relativePaths, [".github/ci.yml", ".gitignore", "Sources/App.swift"])
    }

    func testIncrementalFSEventsUpdateIndexOnCreateRenameAndTrash() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: false)
        let alpha = src.appendingPathComponent("alpha.swift")
        try Data("let alpha = 1\n".utf8).write(to: alpha)

        let model = try makeIsolatedModel()
        let opened = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(opened)
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift"])

        let beta = src.appendingPathComponent("beta.swift")
        try Data("let beta = 2\n".utf8).write(to: beta)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift", "src/beta.swift"])

        let gamma = src.appendingPathComponent("gamma.swift")
        try FileManager.default.moveItem(at: beta, to: gamma)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/alpha.swift", "src/gamma.swift"])

        try FileManager.default.removeItem(at: alpha)
        model.handleFileSystemChange(.directories([src.path: .children]), watchedURLs: [root])
        await model.waitForFileIndexIdle()
        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["src/gamma.swift"])
    }

    func testRootGenerationCancelsStaleIndexBuild() async throws {
        let firstRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        let secondRoot = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }

        try Data("first\n".utf8).write(to: firstRoot.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: secondRoot.appendingPathComponent("second.txt"))

        let model = try makeIsolatedModel(fileIndexDelay: .milliseconds(80))
        let openedFirst = await model.openRootFolder(firstRoot, presentsError: false)
        XCTAssertTrue(openedFirst)

        let openedSecond = await model.openRootFolder(secondRoot, presentsError: false)
        XCTAssertTrue(openedSecond)
        await model.waitForFileIndexIdle()

        XCTAssertEqual(model.indexedFiles.map(\.relativePath), ["second.txt"])
    }

    func testJumpingToFileOpensNewTabWithNavigationWhilePreservingDirtyTab() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.swift")
        let fileB = root.appendingPathComponent("b.swift")
        try Data("let a = 1\n".utf8).write(to: fileA)
        try Data("let b = 2\nlet target = 3\n".utf8).write(to: fileB)

        var promptCount = 0
        let model = try makeIsolatedModel(abandonDocumentPrompt: { _, _ in
            promptCount += 1
            return .cancel
        })

        _ = await model.openRootFolder(root, presentsError: false)
        let openedA = await model.openFile(at: fileA, presentsError: false)
        XCTAssertTrue(openedA)
        model.text = "let a = 999\n"
        XCTAssertTrue(model.isDirty)

        let jumped = await model.openFile(at: fileB, targetLine: 2, targetColumn: 5, targetLength: 6, presentsError: false)
        XCTAssertTrue(jumped)
        XCTAssertEqual(promptCount, 0)
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.documentURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.pendingEditorNavigation?.fileURL, fileB.standardizedFileURL)
        XCTAssertEqual(model.pendingEditorNavigation?.line, 2)
        XCTAssertEqual(model.pendingEditorNavigation?.column, 5)
        XCTAssertEqual(model.pendingEditorNavigation?.length, 6)

        let tabA = try XCTUnwrap(model.tab(for: fileA))
        XCTAssertTrue(tabA.isDirty)
        XCTAssertEqual(tabA.text, "let a = 999\n")
    }

    func testQuickOpenMatcherMatchesBaselineEquivalenceAcrossEdgeCases() {
        let alphaRoot = URL(fileURLWithPath: "/tmp/alpha-root", isDirectory: true)
        let betaRoot = URL(fileURLWithPath: "/tmp/beta-root", isDirectory: true)
        let files: [IndexedWorkspaceFile] = [
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("Sources/Editor.swift"),
                rootURL: alphaRoot,
                relativePath: "Sources/Editor.swift",
                fileSize: 120
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("Sources/EditorPaneController.swift"),
                rootURL: alphaRoot,
                relativePath: "Sources/EditorPaneController.swift",
                fileSize: 240
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("Sources/HTTPRequestHandler.swift"),
                rootURL: alphaRoot,
                relativePath: "Sources/HTTPRequestHandler.swift",
                fileSize: 310
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("Sources/a_b-c.d e.swift"),
                rootURL: alphaRoot,
                relativePath: "Sources/a_b-c.d e.swift",
                fileSize: 90
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("README.md"),
                rootURL: alphaRoot,
                relativePath: "README.md",
                fileSize: 80
            ),
            IndexedWorkspaceFile(
                url: betaRoot.appendingPathComponent("README.md"),
                rootURL: betaRoot,
                relativePath: "README.md",
                fileSize: 85
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("文档/设计规范.md"),
                rootURL: alphaRoot,
                relativePath: "文档/设计规范.md",
                fileSize: 150
            ),
            IndexedWorkspaceFile(
                url: alphaRoot.appendingPathComponent("設定/エディタ.swift"),
                rootURL: alphaRoot,
                relativePath: "設定/エディタ.swift",
                fileSize: 160
            ),
            IndexedWorkspaceFile(
                url: betaRoot.appendingPathComponent("Café/Résumé_Final.txt"),
                rootURL: betaRoot,
                relativePath: "Café/Résumé_Final.txt",
                fileSize: 110
            ),
            IndexedWorkspaceFile(
                url: betaRoot.appendingPathComponent("Assets/🚀LaunchScreen.swift"),
                rootURL: betaRoot,
                relativePath: "Assets/🚀LaunchScreen.swift",
                fileSize: 200
            ),
            IndexedWorkspaceFile(
                url: betaRoot.appendingPathComponent("Sources/file2.swift"),
                rootURL: betaRoot,
                relativePath: "Sources/file2.swift",
                fileSize: 64
            ),
            IndexedWorkspaceFile(
                url: betaRoot.appendingPathComponent("Sources/file10.swift"),
                rootURL: betaRoot,
                relativePath: "Sources/file10.swift",
                fileSize: 64
            ),
        ]

        let duplicate = IndexedWorkspaceFile(
            url: alphaRoot.appendingPathComponent("Sources/Editor.swift"),
            rootURL: alphaRoot,
            relativePath: "Sources/Editor.swift",
            fileSize: 120
        )
        XCTAssertEqual(files[0], duplicate)
        XCTAssertEqual(files[0].hashValue, duplicate.hashValue)

        let recentURLs = [
            files[4].url,
            files[1].url,
            files[4].url,
            URL(fileURLWithPath: "/tmp/not-indexed.swift"),
        ]
        let queries = [
            "",
            "   ",
            "e",
            "ed",
            "epc",
            "Editor.swift",
            "a_b",
            "设计",
            "café",
            "🚀",
            "beta/readme",
            "file",
            "nonexistent-xyz",
        ]

        for multiRoot in [false, true] {
            for limit in [3, 100] {
                for query in queries {
                    let expected = BaselineQuickOpenMatcher.rank(
                        query: query,
                        files: files,
                        recentFileURLs: recentURLs,
                        multiRoot: multiRoot,
                        limit: limit
                    )
                    let actual = QuickOpenMatcher.rank(
                        query: query,
                        files: files,
                        recentFileURLs: recentURLs,
                        multiRoot: multiRoot,
                        limit: limit
                    )
                    assertEquivalentResults(actual, expected, context: "query=\(query) multiRoot=\(multiRoot) limit=\(limit)")
                }
            }
        }

        let sortedSingleRoot = files
            .filter { $0.rootURL == alphaRoot }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        let expectedSortedEmpty = BaselineQuickOpenMatcher.rank(
            query: "",
            files: sortedSingleRoot,
            recentFileURLs: recentURLs,
            multiRoot: false,
            limit: 5
        )
        let actualSortedEmpty = QuickOpenMatcher.rank(
            query: "",
            files: sortedSingleRoot,
            recentFileURLs: recentURLs,
            multiRoot: false,
            filesAreSortedByRelativePath: true,
            limit: 5
        )
        assertEquivalentResults(actualSortedEmpty, expectedSortedEmpty, context: "sorted-empty")
    }

    func testQuickOpenSearchActorRunsOffMainThreadCancelsStaleGenerationsAndResolvesActiveQuery() async {
        let root = URL(fileURLWithPath: "/tmp/async-quick-open", isDirectory: true)
        let files = [
            IndexedWorkspaceFile(
                url: root.appendingPathComponent("Sources/Editor.swift"),
                rootURL: root,
                relativePath: "Sources/Editor.swift",
                fileSize: 100
            ),
            IndexedWorkspaceFile(
                url: root.appendingPathComponent("README.md"),
                rootURL: root,
                relativePath: "README.md",
                fileSize: 80
            ),
        ]

        let mainThreadFlags = LockedFlagRecorder()
        let actor = QuickOpenSearchActor(
            testDelay: .milliseconds(50),
            executionObserver: { isMainThread in
                mainThreadFlags.record(isMainThread)
            }
        )
        let state = QuickOpenSearchState(searchActor: actor)

        state.scheduleSearch(
            query: "Editor",
            files: files,
            recentFileURLs: [],
            multiRoot: false,
            filesAreSortedByRelativePath: true,
            limit: 100
        )
        XCTAssertTrue(state.hasPendingSearch)

        state.scheduleSearch(
            query: "README",
            files: files,
            recentFileURLs: [],
            multiRoot: false,
            filesAreSortedByRelativePath: true,
            limit: 100
        )

        let resolved = await state.resolveCurrentResults()
        XCTAssertEqual(resolved.map(\.file.fileName), ["README.md"])
        XCTAssertEqual(state.results.map(\.file.fileName), ["README.md"])
        XCTAssertFalse(state.isSearching)
        XCTAssertFalse(state.hasPendingSearch)

        let recordedFlags = mainThreadFlags.snapshot()
        XCTAssertFalse(recordedFlags.isEmpty)
        XCTAssertTrue(recordedFlags.allSatisfy { !$0 })

        state.scheduleSearch(
            query: "Editor",
            files: files,
            recentFileURLs: [],
            multiRoot: false,
            filesAreSortedByRelativePath: true,
            limit: 100
        )
        state.cancelSearch()
        let cancelledResults = await state.resolveCurrentResults()
        XCTAssertTrue(cancelledResults.isEmpty)
        XCTAssertFalse(state.isSearching)
    }

    func testQuickOpenBenchmarkAndEquivalenceOn20kFixture() {
        runSyntheticBenchmarkSuite(fileCount: 20_000)
    }

    func testQuickOpenBenchmarkAndEquivalenceOn50kFixture() async {
        let fixture = makeSyntheticFiles(count: 50_000)
        let clock = ContinuousClock()
        let state = QuickOpenSearchState()
        let mainThreadDispatch = clock.measure {
            state.scheduleSearch(
                query: "edp",
                files: fixture.files,
                recentFileURLs: fixture.recentURLs,
                multiRoot: false,
                filesAreSortedByRelativePath: false,
                limit: 100
            )
        }
        await state.waitForSearchIdle()
        XCTAssertLessThan(
            durationMilliseconds(mainThreadDispatch),
            20.0,
            "Scheduling async Quick Open search on MainActor should stay non-blocking"
        )
        XCTAssertEqual(state.results.count, 100)

        runSyntheticBenchmarkSuite(fileCount: 50_000, prebuiltFixture: fixture)
    }

    private func runSyntheticBenchmarkSuite(
        fileCount: Int,
        prebuiltFixture: (files: [IndexedWorkspaceFile], recentURLs: [URL])? = nil
    ) {
        let fixture = prebuiltFixture ?? makeSyntheticFiles(count: fileCount)
        let queries = ["", "e", "edp", "editctrl"]
        let clock = ContinuousClock()

        for query in queries {
            var baselineResults: [QuickOpenResult] = []
            let baselineDuration = clock.measure {
                baselineResults = BaselineQuickOpenMatcher.rank(
                    query: query,
                    files: fixture.files,
                    recentFileURLs: fixture.recentURLs,
                    multiRoot: false,
                    limit: 100
                )
            }

            var optimizedResults: [QuickOpenResult] = []
            let optimizedDuration = clock.measure {
                optimizedResults = QuickOpenMatcher.rank(
                    query: query,
                    files: fixture.files,
                    recentFileURLs: fixture.recentURLs,
                    multiRoot: false,
                    limit: 100
                )
            }

            assertEquivalentResults(
                optimizedResults,
                baselineResults,
                context: "benchmark count=\(fileCount) query=\(query)"
            )

            let baselineMs = durationMilliseconds(baselineDuration)
            let optimizedMs = durationMilliseconds(optimizedDuration)
            let reduction = baselineMs > 0 ? (1.0 - optimizedMs / baselineMs) * 100.0 : 0.0
            XCTAssertLessThan(
                optimizedMs,
                baselineMs * 0.20,
                String(
                    format: "Expected >=80%% reduction for count=%d query='%@' (baseline=%.2fms optimized=%.2fms reduction=%.1f%%)",
                    fileCount,
                    query,
                    baselineMs,
                    optimizedMs,
                    reduction
                )
            )
        }
    }

    private func makeSyntheticFiles(count: Int) -> (files: [IndexedWorkspaceFile], recentURLs: [URL]) {
        let root = URL(fileURLWithPath: "/tmp/synthetic-repo-\(count)", isDirectory: true)
        let modules = ["Sources", "Core", "Features", "UI", "Services", "Tests", "Docs", "Packages", "Tools", "Plugins"]
        let stems = [
            "EditorPaneController",
            "WorkspaceIndexService",
            "ProjectSearchMatcher",
            "DocumentStorageManager",
            "SyntaxHighlightEngine",
            "QuickOpenOverlayView",
            "TabBarLayoutHelper",
            "FileTreeNodeModel",
            "diff_renderer",
            "status-bar-item",
        ]
        let extensions = ["swift", "md", "json", "txt", "yml"]

        var files: [IndexedWorkspaceFile] = []
        files.reserveCapacity(count)

        for i in 0..<count {
            let permuted = (i * 7919 + 104729) % count
            let module = modules[permuted % modules.count]
            let group = (permuted / modules.count) % 40
            let stem = stems[(permuted / 400) % stems.count]
            let ext = extensions[permuted % extensions.count]
            let relativePath = "\(module)/Group\(group)/\(stem)_\(permuted).\(ext)"
            let url = root.appendingPathComponent(relativePath)
            files.append(
                IndexedWorkspaceFile(
                    url: url,
                    rootURL: root,
                    relativePath: relativePath,
                    fileSize: (permuted % 4096) + 64
                )
            )
        }

        let recentIndices = stride(from: 17, to: min(count, 12_000), by: 1_000)
        let recentURLs = recentIndices.map { files[$0].url }
        return (files, recentURLs)
    }

    private func durationMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1_000_000_000_000_000.0
    }

    private func assertEquivalentResults(
        _ actual: [QuickOpenResult],
        _ expected: [QuickOpenResult],
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.map(\.file.url), expected.map(\.file.url), "URLs mismatch (\(context))", file: file, line: line)
        XCTAssertEqual(actual.map(\.score), expected.map(\.score), "Scores mismatch (\(context))", file: file, line: line)
        XCTAssertEqual(
            actual.map(\.matchedFileNameIndices),
            expected.map(\.matchedFileNameIndices),
            "FileName indices mismatch (\(context))",
            file: file,
            line: line
        )
        XCTAssertEqual(
            actual.map(\.matchedPathIndices),
            expected.map(\.matchedPathIndices),
            "Path indices mismatch (\(context))",
            file: file,
            line: line
        )
    }

    private func makeIsolatedModel(
        fileIndexDelay: Duration? = nil,
        abandonDocumentPrompt: (@MainActor (String, ExternalDocumentState) -> AbandonDocumentDecision)? = nil
    ) throws -> WorkspaceModel {
        let suiteName = "FolbiTests.QuickOpen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            fileIndexDelay: fileIndexDelay,
            abandonDocumentPrompt: abandonDocumentPrompt ?? { _, _ in .discard }
        )
    }
}

private final class LockedFlagRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []

    func record(_ value: Bool) {
        lock.lock()
        flags.append(value)
        lock.unlock()
    }

    func snapshot() -> [Bool] {
        lock.lock()
        let copy = flags
        lock.unlock()
        return copy
    }
}

private enum BaselineQuickOpenMatcher {
    static func rank(
        query: String,
        files: [IndexedWorkspaceFile],
        recentFileURLs: [URL] = [],
        multiRoot: Bool = false,
        limit: Int = 100
    ) -> [QuickOpenResult] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var recencyRankByURL: [URL: Int] = [:]
        recencyRankByURL.reserveCapacity(recentFileURLs.count)
        for (index, url) in recentFileURLs.enumerated() {
            let standardized = url.standardizedFileURL
            if recencyRankByURL[standardized] == nil {
                recencyRankByURL[standardized] = index
            }
        }

        if trimmed.isEmpty {
            let ordered = files.sorted { lhs, rhs in
                let lhsRecent = recencyRankByURL[lhs.url]
                let rhsRecent = recencyRankByURL[rhs.url]
                switch (lhsRecent, rhsRecent) {
                case let (l?, r?):
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
                }
            }
            return ordered.prefix(limit).map { file in
                let bonus = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)
                return QuickOpenResult(
                    file: file,
                    score: bonus,
                    matchedFileNameIndices: [],
                    matchedPathIndices: []
                )
            }
        }

        let needle = trimmed.lowercased().filter { !$0.isWhitespace }.map { String($0) }
        guard !needle.isEmpty else { return [] }

        var scored: [QuickOpenResult] = []
        scored.reserveCapacity(min(files.count, limit))

        for file in files {
            let recency = recencyBonus(for: file.url, recencyRankByURL: recencyRankByURL)
            let displayPath = file.displayPath(includeRootName: multiRoot)

            let fileNameMatch = fuzzyMatch(needle: needle, in: file.fileName, isFileName: true)
            let pathMatch = fuzzyMatch(needle: needle, in: displayPath, isFileName: false)

            guard fileNameMatch != nil || pathMatch != nil else { continue }

            let bestScore: Int
            let fileNameIndices: [Int]
            let pathIndices: [Int]

            switch (fileNameMatch, pathMatch) {
            case let (fn?, pm?):
                let fnScore = fn.score + 40
                if fnScore >= pm.score {
                    bestScore = fnScore + recency
                    fileNameIndices = fn.indices
                    pathIndices = []
                } else {
                    bestScore = pm.score + recency
                    fileNameIndices = []
                    pathIndices = pm.indices
                }
            case let (fn?, nil):
                bestScore = fn.score + 40 + recency
                fileNameIndices = fn.indices
                pathIndices = []
            case let (nil, pm?):
                bestScore = pm.score + recency
                fileNameIndices = []
                pathIndices = pm.indices
            case (nil, nil):
                continue
            }

            scored.append(
                QuickOpenResult(
                    file: file,
                    score: bestScore,
                    matchedFileNameIndices: fileNameIndices,
                    matchedPathIndices: pathIndices
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.file.fileName.count != rhs.file.fileName.count {
                return lhs.file.fileName.count < rhs.file.fileName.count
            }
            return lhs.file.relativePath.localizedStandardCompare(rhs.file.relativePath) == .orderedAscending
        }

        if scored.count > limit {
            return Array(scored.prefix(limit))
        }
        return scored
    }

    private struct MatchScore {
        let score: Int
        let indices: [Int]
    }

    private static func recencyBonus(for url: URL, recencyRankByURL: [URL: Int]) -> Int {
        guard let rank = recencyRankByURL[url] else { return 0 }
        return max(5, 60 - rank * 3)
    }

    private static func fuzzyMatch(
        needle: [String],
        in haystack: String,
        isFileName: Bool
    ) -> MatchScore? {
        let originalChars = Array(haystack)
        guard needle.count <= originalChars.count else { return nil }
        let loweredChars = originalChars.map { $0.lowercased() }

        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(needle.count)

        var needleIndex = 0
        for (hayIndex, char) in loweredChars.enumerated() {
            if char == needle[needleIndex] {
                matchedIndices.append(hayIndex)
                needleIndex += 1
                if needleIndex == needle.count {
                    break
                }
            }
        }

        guard needleIndex == needle.count else { return nil }

        var score = 0
        if isFileName && needle.count == originalChars.count {
            score += 120
        }

        var previousIndex = -2
        for (position, index) in matchedIndices.enumerated() {
            score += 10
            if index == previousIndex + 1 {
                score += 18
            }
            if index == 0 {
                score += position == 0 ? 28 : 12
            } else {
                let prev = originalChars[index - 1]
                let curr = originalChars[index]
                if prev == "/" || prev == "_" || prev == "-" || prev == "." || prev == " " {
                    score += 20
                } else if prev.isLowercase && curr.isUppercase {
                    score += 16
                }
            }
            previousIndex = index
        }

        if let first = matchedIndices.first, let last = matchedIndices.last {
            let span = (last - first + 1) - needle.count
            score -= min(span, 40)
            score -= min(first, 25)
        }
        score -= min(originalChars.count / 6, 20)

        return MatchScore(score: score, indices: matchedIndices)
    }
}
