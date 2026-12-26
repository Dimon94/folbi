import Foundation
import XCTest
@testable import Folbi

@MainActor
final class ProjectSearchTests: XCTestCase {
    func testProjectSearchSupportsCaseWholeWordRegexAndGlobFilters() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourcesDir = root.appendingPathComponent("Sources", isDirectory: true)
        let testsDir = root.appendingPathComponent("Tests", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcesDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: testsDir, withIntermediateDirectories: false)

        let mainFile = sourcesDir.appendingPathComponent("Main.swift")
        let helperFile = sourcesDir.appendingPathComponent("Helper.txt")
        let testFile = testsDir.appendingPathComponent("MainTests.swift")

        try Data("let token = 1\nlet TokenValue = 2\nlet TOKEN = 3\n".utf8).write(to: mainFile)
        try Data("token in text file\n".utf8).write(to: helperFile)
        try Data("func testToken() { let token = 4 }\n".utf8).write(to: testFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor()

        let caseSensitive = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "Token", isCaseSensitive: true),
            files: files
        )
        XCTAssertEqual(caseSensitive.groups.flatMap(\.matches).count, 2)

        let wholeWord = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "token", isCaseSensitive: true, isWholeWord: true),
            files: files
        )
        XCTAssertEqual(wholeWord.groups.flatMap(\.matches).count, 3)

        let regexMatches = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "let\\s+\\w+\\s*=\\s*[0-9]+", isRegularExpression: true),
            files: files
        )
        XCTAssertEqual(regexMatches.groups.flatMap(\.matches).count, 4)

        let filtered = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(
                text: "token",
                includeGlob: "*.swift",
                excludeGlob: "Tests/**"
            ),
            files: files
        )
        XCTAssertEqual(filtered.groups.map(\.file.relativePath), ["Sources/Main.swift"])

        let invalidRegex = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "[unclosed", isRegularExpression: true),
            files: files
        )
        XCTAssertNotNil(invalidRegex.regexError)
    }

    func testProjectSearchSkipsBinaryNonUTF8AndOversizedFiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let validFile = root.appendingPathComponent("valid.txt")
        let binaryFile = root.appendingPathComponent("binary.dat")
        let nonUTF8File = root.appendingPathComponent("latin1.txt")
        let largeFile = root.appendingPathComponent("large.txt")

        try Data("needle here\n".utf8).write(to: validFile)
        try Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x00, 0x01]).write(to: binaryFile)
        try Data([0xFF, 0xFE, 0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65]).write(to: nonUTF8File)
        try Data(String(repeating: "needle\n", count: 400).utf8).write(to: largeFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor(maxDocumentBytes: 1_024)

        let outcome = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "needle"),
            files: files
        )

        XCTAssertEqual(outcome.groups.map(\.file.relativePath), ["valid.txt"])
        XCTAssertEqual(outcome.totalMatches, 1)
    }

    func testProjectSearchRespectsMaxMatchesTruncationAndCancellation() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.txt")
        let fileB = root.appendingPathComponent("b.txt")
        try Data(Array(repeating: "match line", count: 20).joined(separator: "\n").utf8).write(to: fileA)
        try Data(Array(repeating: "match line", count: 20).joined(separator: "\n").utf8).write(to: fileB)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])

        let cappedActor = ProjectSearchActor()
        let cappedOutcome = await collectSearch(
            actor: cappedActor,
            query: ProjectSearchQuery(text: "match", maxMatches: 10),
            files: files
        )
        XCTAssertEqual(cappedOutcome.totalMatches, 10)
        XCTAssertTrue(cappedOutcome.truncated)

        let slowActor = ProjectSearchActor(testDelay: .milliseconds(80))
        let state = ProjectSearchState(searchActor: slowActor)
        state.queryText = "match"
        state.runSearch(files: files, debounce: nil)
        state.queryText = "nonexistent-term"
        state.runSearch(files: files, debounce: nil)
        await state.waitForSearchIdle()

        XCTAssertFalse(state.isSearching)
        XCTAssertEqual(state.totalMatches, 0)
        XCTAssertTrue(state.groups.isEmpty)
    }

    func testEditorNavigationTargetComputesClampedUTF16Range() {
        let url = URL(fileURLWithPath: "/tmp/sample.swift")
        let text = "line1\r\nhello world\nthird"

        let target = EditorNavigationTarget(fileURL: url, line: 2, column: 7, length: 5)
        let range = target.utf16Range(in: text)
        XCTAssertEqual((text as NSString).substring(with: range), "world")

        let clampedTarget = EditorNavigationTarget(fileURL: url, line: 99, column: 99, length: 10)
        let clampedRange = clampedTarget.utf16Range(in: text)
        XCTAssertEqual(clampedRange.location, (text as NSString).length)
        XCTAssertEqual(clampedRange.length, 0)
    }

    func testProjectSearchParityAcrossLineEndingsUnicodeWholeWordAndRegexEdgeCases() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let lfFile = root.appendingPathComponent("lf.txt")
        let crlfFile = root.appendingPathComponent("crlf.txt")
        let unicodeFile = root.appendingPathComponent("unicode.txt")
        let crossLineFile = root.appendingPathComponent("crossline.txt")
        let nulProbeFile = root.appendingPathComponent("late_nul.txt")
        let earlyNulFile = root.appendingPathComponent("early_nul.dat")

        try Data("alpha beta alpha\n\n  alpha gamma alpha\nfoo\n".utf8).write(to: lfFile)
        try Data("first line\r\n\r\nalpha and alpha\r\nendLine\r\n".utf8).write(to: crlfFile)
        try Data("café CAFÉ café_1 😀alpha😀 xa a a\nnaïve\u{0301} token_2 token\n".utf8).write(to: unicodeFile)
        try Data("foo\nbar\nfoo bar\nfoo\nfoo baz\nfoo bar foo\nbaz\n".utf8).write(to: crossLineFile)

        var lateNulBytes = Data(repeating: 0x61, count: 8_200)
        lateNulBytes.append(0x00)
        lateNulBytes.append(contentsOf: "\nlate_nul_marker\n".utf8)
        try lateNulBytes.write(to: nulProbeFile)

        var earlyNulBytes = Data(repeating: 0x61, count: 100)
        earlyNulBytes.append(0x00)
        earlyNulBytes.append(contentsOf: "\nearly_nul_marker\n".utf8)
        try earlyNulBytes.write(to: earlyNulFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor()

        let queries: [ProjectSearchQuery] = [
            ProjectSearchQuery(text: "alpha", isCaseSensitive: true),
            ProjectSearchQuery(text: "café", isCaseSensitive: false),
            ProjectSearchQuery(text: "café", isCaseSensitive: true, isWholeWord: true),
            ProjectSearchQuery(text: "a a", isCaseSensitive: true, isWholeWord: true),
            ProjectSearchQuery(text: "token", isCaseSensitive: true, isWholeWord: true),
            ProjectSearchQuery(text: "alpha", isCaseSensitive: true, isWholeWord: true),
            ProjectSearchQuery(text: "^alpha", isRegularExpression: true),
            ProjectSearchQuery(text: "endLine$", isRegularExpression: true),
            ProjectSearchQuery(text: "^foo$", isRegularExpression: true),
            ProjectSearchQuery(text: "foo\\s+bar", isRegularExpression: true),
            ProjectSearchQuery(text: "foo\\s+\\w+", isRegularExpression: true),
            ProjectSearchQuery(text: "\\s*\\w+", isRegularExpression: true),
            ProjectSearchQuery(text: "alpha", isCaseSensitive: true, maxMatches: 3),
            ProjectSearchQuery(text: "alpha\nbeta", isCaseSensitive: true),
            ProjectSearchQuery(text: "never_matches_anything_here", isCaseSensitive: true),
            ProjectSearchQuery(text: "never_matches_\\d+", isRegularExpression: true)
        ]

        let parityFiles = files.filter { $0.fileName != "late_nul.txt" && $0.fileName != "early_nul.dat" }
        for query in queries {
            let actual = await collectSearch(actor: searchActor, query: query, files: parityFiles)
            let expected = await Self.runBaselineSearch(
                query: query,
                files: parityFiles,
                maxDocumentBytes: DocumentIO.maximumDocumentBytes
            )

            XCTAssertEqual(actual.totalMatches, expected.totalMatches, "totalMatches mismatch for query \(query)")
            XCTAssertEqual(actual.truncated, expected.truncated, "truncated mismatch for query \(query)")
            if !query.text.contains("\n") && query.maxMatches > 10 {
                let actualByFile = Dictionary(uniqueKeysWithValues: actual.groups.map { ($0.file.relativePath, $0.matches) })
                let expectedByFile = Dictionary(uniqueKeysWithValues: expected.groups.map { ($0.file.relativePath, $0.matches) })
                XCTAssertEqual(actualByFile, expectedByFile, "per-file matches mismatch for query \(query)")
            }
        }

        let lateNulResult = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "late_nul_marker"),
            files: files
        )
        XCTAssertEqual(lateNulResult.groups.map(\.file.relativePath), ["late_nul.txt"])
        XCTAssertEqual(lateNulResult.totalMatches, 1)

        let earlyNulResult = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "early_nul_marker"),
            files: files
        )
        XCTAssertTrue(earlyNulResult.groups.isEmpty)
        XCTAssertEqual(earlyNulResult.totalMatches, 0)

        let multiMatchLF = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "alpha", isCaseSensitive: true),
            files: files.filter { $0.fileName == "lf.txt" }
        )
        let lfMatches = try XCTUnwrap(multiMatchLF.groups.first?.matches)
        XCTAssertEqual(lfMatches.map(\.lineNumber), [1, 1, 3, 3])
        XCTAssertEqual(lfMatches.map(\.column), [1, 12, 3, 15])
        XCTAssertEqual(lfMatches.map(\.matchUTF16LocationInSnippet), [0, 11, 0, 12])

        let crlfEndAnchor = await collectSearch(
            actor: searchActor,
            query: ProjectSearchQuery(text: "endLine$", isRegularExpression: true),
            files: files.filter { $0.fileName == "crlf.txt" }
        )
        let crlfMatches = try XCTUnwrap(crlfEndAnchor.groups.first?.matches)
        XCTAssertEqual(crlfMatches.count, 1)
        XCTAssertEqual(crlfMatches[0].lineNumber, 4)
        XCTAssertEqual(crlfMatches[0].column, 1)
        XCTAssertEqual(crlfMatches[0].lineText, "endLine")
    }

    func testProjectSearchBenchmarkBaselineVsWholeFileMatching() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fillerLine = "let benchmarkFiller = \"alpha beta gamma delta epsilon zeta\";\n"
        let baseBody = String(repeating: fillerLine, count: 299)
        for index in 0..<1_000 {
            let tailLine = index.isMultiple(of: 10)
                ? "let metricValue_\(index) = \(index)\n"
                : fillerLine
            let fileURL = root.appendingPathComponent("file_\(index).swift")
            try Data((baseBody + tailLine).utf8).write(to: fileURL)
        }

        let largeLine = "let largeTextPayload = \"0123456789abcdef0123456789abcdef012345\";\n"
        let largeLineBytes = largeLine.utf8.count
        let repeatCount = (DocumentIO.maximumDocumentBytes - 64) / largeLineBytes
        let largeContent = String(repeating: largeLine, count: repeatCount)
        let largeFileURL = root.appendingPathComponent("large_5mib.txt")
        try Data(largeContent.utf8).write(to: largeFileURL)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        XCTAssertEqual(files.count, 1_001)

        let searchActor = ProjectSearchActor()
        let zeroMatchLiteralQuery = ProjectSearchQuery(text: "nonexistent_benchmark_symbol_xyz")
        let matchingRegexQuery = ProjectSearchQuery(
            text: "let\\s+metricValue_\\d+\\s*=\\s*\\d+",
            isRegularExpression: true
        )

        let iterations = 3
        let baselineLiteral = await measureMedianDuration(iterations: iterations) {
            await Self.runBaselineSearch(
                query: zeroMatchLiteralQuery,
                files: files,
                maxDocumentBytes: DocumentIO.maximumDocumentBytes
            )
        }
        let postFixLiteral = await measureMedianDuration(iterations: iterations) {
            await collectSearch(actor: searchActor, query: zeroMatchLiteralQuery, files: files)
        }

        let baselineRegex = await measureMedianDuration(iterations: iterations) {
            await Self.runBaselineSearch(
                query: matchingRegexQuery,
                files: files,
                maxDocumentBytes: DocumentIO.maximumDocumentBytes
            )
        }
        let postFixRegex = await measureMedianDuration(iterations: iterations) {
            await collectSearch(actor: searchActor, query: matchingRegexQuery, files: files)
        }

        XCTAssertEqual(postFixLiteral.lastOutcome.totalMatches, 0)
        XCTAssertEqual(baselineLiteral.lastOutcome.totalMatches, 0)
        XCTAssertEqual(postFixRegex.lastOutcome.totalMatches, 100)
        XCTAssertEqual(baselineRegex.lastOutcome.totalMatches, 100)
        XCTAssertLessThan(postFixLiteral.median, baselineLiteral.median)
        XCTAssertLessThan(postFixRegex.median, baselineRegex.median)
    }

    private func measureMedianDuration(
        iterations: Int,
        operation: () async -> SearchOutcome
    ) async -> (median: Duration, lastOutcome: SearchOutcome) {
        let clock = ContinuousClock()
        var samples: [Duration] = []
        var lastOutcome = SearchOutcome()
        for _ in 0..<iterations {
            let start = clock.now
            lastOutcome = await operation()
            samples.append(start.duration(to: clock.now))
        }
        let sorted = samples.sorted()
        return (sorted[sorted.count / 2], lastOutcome)
    }

    private nonisolated static func runBaselineSearch(
        query: ProjectSearchQuery,
        files: [IndexedWorkspaceFile],
        maxDocumentBytes: Int
    ) async -> SearchOutcome {
        var outcome = SearchOutcome()
        guard !query.text.isEmpty else { return outcome }

        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if !query.isCaseSensitive {
            options.insert(.caseInsensitive)
        }
        var pattern = query.isRegularExpression
            ? query.text
            : NSRegularExpression.escapedPattern(for: query.text)
        if query.isWholeWord {
            pattern = "(?<!\\w)(?:\(pattern))(?!\\w)"
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            outcome.regexError = "invalid"
            return outcome
        }

        let candidateFiles = files.filter { $0.fileSize <= maxDocumentBytes }
        let concurrency = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        var searchedFileCount = 0

        await withTaskGroup(of: ProjectSearchFileGroup?.self) { group in
            var nextIndex = 0
            let initialBatch = min(concurrency, candidateFiles.count)
            for _ in 0..<initialBatch {
                let file = candidateFiles[nextIndex]
                nextIndex += 1
                group.addTask {
                    Self.baselineSearchFile(
                        file,
                        regex: regex,
                        maxDocumentBytes: maxDocumentBytes,
                        maxMatchesPerFile: query.maxMatches
                    )
                }
            }

            while let result = await group.next() {
                searchedFileCount += 1
                if let fileGroup = result, !fileGroup.matches.isEmpty {
                    let remaining = query.maxMatches - outcome.totalMatches
                    if remaining <= 0 {
                        outcome.truncated = true
                        group.cancelAll()
                        break
                    }
                    if fileGroup.matches.count >= remaining {
                        let clipped = Array(fileGroup.matches.prefix(remaining))
                        outcome.totalMatches += clipped.count
                        outcome.truncated = fileGroup.matches.count > remaining || searchedFileCount < candidateFiles.count
                        outcome.groups.append(ProjectSearchFileGroup(file: fileGroup.file, matches: clipped))
                        if outcome.totalMatches >= query.maxMatches {
                            group.cancelAll()
                            break
                        }
                    } else {
                        outcome.totalMatches += fileGroup.matches.count
                        outcome.groups.append(fileGroup)
                    }
                }

                if nextIndex < candidateFiles.count && outcome.totalMatches < query.maxMatches {
                    let file = candidateFiles[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        Self.baselineSearchFile(
                            file,
                            regex: regex,
                            maxDocumentBytes: maxDocumentBytes,
                            maxMatchesPerFile: query.maxMatches
                        )
                    }
                }
            }
        }

        return outcome
    }

    private nonisolated static func baselineSearchFile(
        _ file: IndexedWorkspaceFile,
        regex: NSRegularExpression,
        maxDocumentBytes: Int,
        maxMatchesPerFile: Int
    ) -> ProjectSearchFileGroup? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                  data.count <= maxDocumentBytes,
                  !data.contains(0),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }

            let nsText = text as NSString
            let totalLength = nsText.length
            guard totalLength > 0 else { return nil }

            var matches: [ProjectSearchLineMatch] = []
            var lineNumber = 1
            var cursor = 0

            while cursor < totalLength {
                let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
                var contentLength = lineRange.length
                while contentLength > 0 {
                    let tailChar = nsText.character(at: lineRange.location + contentLength - 1)
                    if tailChar == 0x000A || tailChar == 0x000D {
                        contentLength -= 1
                    } else {
                        break
                    }
                }
                let contentRange = NSRange(location: lineRange.location, length: contentLength)
                if contentLength > 0 {
                    let lineMatches = regex.matches(in: text, options: [], range: contentRange)
                    for match in lineMatches {
                        guard match.range.length > 0 else { continue }
                        let column = (match.range.location - contentRange.location) + 1
                        let rawLine = nsText.substring(with: contentRange)
                        let snippet = baselineBuildSnippet(
                            line: rawLine,
                            matchOffset: match.range.location - contentRange.location,
                            matchLength: match.range.length
                        )
                        matches.append(
                            ProjectSearchLineMatch(
                                id: "\(file.url.path):\(lineNumber):\(column):\(matches.count)",
                                fileURL: file.url,
                                lineNumber: lineNumber,
                                column: column,
                                matchUTF16Length: match.range.length,
                                lineText: snippet.text,
                                matchUTF16LocationInSnippet: snippet.matchLocation,
                                matchUTF16LengthInSnippet: snippet.matchLength
                            )
                        )
                        if matches.count >= maxMatchesPerFile {
                            return ProjectSearchFileGroup(file: file, matches: matches)
                        }
                    }
                }
                cursor = lineRange.location + lineRange.length
                lineNumber += 1
            }

            return matches.isEmpty ? nil : ProjectSearchFileGroup(file: file, matches: matches)
        }
    }

    private nonisolated static func baselineBuildSnippet(
        line: String,
        matchOffset: Int,
        matchLength: Int,
        maxSnippetUTF16Length: Int = 180
    ) -> (text: String, matchLocation: Int, matchLength: Int) {
        let nsLine = line as NSString
        var trimStart = 0
        while trimStart < nsLine.length {
            let ch = nsLine.character(at: trimStart)
            if ch == 0x0020 || ch == 0x0009 {
                trimStart += 1
            } else {
                break
            }
        }
        let adjustedOffset = max(0, matchOffset - trimStart)
        let trimmed = trimStart > 0 ? nsLine.substring(from: trimStart) : line
        let nsTrimmed = trimmed as NSString

        if nsTrimmed.length <= maxSnippetUTF16Length {
            let clampedLocation = min(adjustedOffset, nsTrimmed.length)
            let clampedLength = min(matchLength, max(0, nsTrimmed.length - clampedLocation))
            return (trimmed, clampedLocation, clampedLength)
        }

        let leadingContext = 48
        let windowStart = max(0, min(adjustedOffset - leadingContext, nsTrimmed.length - maxSnippetUTF16Length))
        let windowLength = min(maxSnippetUTF16Length, nsTrimmed.length - windowStart)
        let safeRange = nsTrimmed.rangeOfComposedCharacterSequences(
            for: NSRange(location: windowStart, length: windowLength)
        )
        let prefix = safeRange.location > 0 ? "…" : ""
        let suffix = (safeRange.location + safeRange.length) < nsTrimmed.length ? "…" : ""
        let slice = nsTrimmed.substring(with: safeRange)
        let snippetText = prefix + slice + suffix
        let prefixLen = (prefix as NSString).length
        let matchLoc = max(0, adjustedOffset - safeRange.location) + prefixLen
        let clampedLoc = min(matchLoc, (snippetText as NSString).length)
        let clampedLen = min(matchLength, max(0, (snippetText as NSString).length - clampedLoc))
        return (snippetText, clampedLoc, clampedLen)
    }

    private struct SearchOutcome: Sendable {
        var groups: [ProjectSearchFileGroup] = []
        var totalMatches = 0
        var truncated = false
        var regexError: String?
    }

    private func collectSearch(
        actor: ProjectSearchActor,
        query: ProjectSearchQuery,
        files: [IndexedWorkspaceFile]
    ) async -> SearchOutcome {
        var outcome = SearchOutcome()
        let stream = await actor.search(query: query, files: files)
        for await event in stream {
            switch event {
            case .fileMatches(let group):
                outcome.groups.append(group)
            case .completed(let total, _, let truncated):
                outcome.totalMatches = total
                outcome.truncated = truncated
            case .invalidRegularExpression(let message):
                outcome.regexError = message
            }
        }
        return outcome
    }
}
