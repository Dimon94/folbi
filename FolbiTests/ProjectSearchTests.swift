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

    func testProjectReplaceLiteralWholeWordAndRegexCaptureGroups() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let literalFile = root.appendingPathComponent("Literal.swift")
        let wholeWordFile = root.appendingPathComponent("WholeWord.swift")
        let regexFile = root.appendingPathComponent("Regex.swift")

        try Data("let value = foo\nlet other = foo\n".utf8).write(to: literalFile)
        try Data("let token = 1\nlet tokenValue = 2\nlet my_token = token\n".utf8).write(to: wholeWordFile)
        try Data("let item_12 = fetch(42)\nlet item_7 = fetch(9)\n".utf8).write(to: regexFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor()

        let literalQuery = ProjectSearchQuery(text: "foo", includeGlob: "Literal.swift")
        let literalOutcome = await searchActor.replaceClosedFiles(
            query: literalQuery,
            replacement: "$1_bar",
            files: files
        )
        XCTAssertNil(literalOutcome.regexError)
        XCTAssertEqual(literalOutcome.modifiedFileCount, 1)
        XCTAssertEqual(literalOutcome.replacedMatchCount, 2)
        XCTAssertEqual(
            try String(contentsOf: literalFile, encoding: .utf8),
            "let value = $1_bar\nlet other = $1_bar\n"
        )

        let wholeWordQuery = ProjectSearchQuery(
            text: "token",
            isCaseSensitive: true,
            isWholeWord: true,
            includeGlob: "WholeWord.swift"
        )
        let wholeWordOutcome = await searchActor.replaceClosedFiles(
            query: wholeWordQuery,
            replacement: "symbol",
            files: files
        )
        XCTAssertEqual(wholeWordOutcome.modifiedFileCount, 1)
        XCTAssertEqual(wholeWordOutcome.replacedMatchCount, 2)
        XCTAssertEqual(
            try String(contentsOf: wholeWordFile, encoding: .utf8),
            "let symbol = 1\nlet tokenValue = 2\nlet my_token = symbol\n"
        )

        let regexQuery = ProjectSearchQuery(
            text: "item_(\\d+)\\s*=\\s*fetch\\((\\d+)\\)",
            isRegularExpression: true,
            includeGlob: "Regex.swift"
        )
        let searchBeforeReplace = await collectSearch(
            actor: searchActor,
            query: regexQuery,
            files: files
        )
        let firstMatch = try XCTUnwrap(searchBeforeReplace.groups.first?.matches.first)
        let preview = ProjectSearchActor.previewReplacement(
            for: firstMatch,
            query: regexQuery,
            replacement: "entry_$1 = load($2) [$0]"
        )
        XCTAssertEqual(preview, "entry_12 = load(42) [item_12 = fetch(42)]")

        let regexOutcome = await searchActor.replaceClosedFiles(
            query: regexQuery,
            replacement: "entry_$1 = load($2)",
            files: files
        )
        XCTAssertEqual(regexOutcome.modifiedFileCount, 1)
        XCTAssertEqual(regexOutcome.replacedMatchCount, 2)
        XCTAssertEqual(
            try String(contentsOf: regexFile, encoding: .utf8),
            "let entry_12 = load(42)\nlet entry_7 = load(9)\n"
        )
    }

    func testProjectReplacePerFileAndSingleMatchLeaveOtherMatchesUntouched() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("A.swift")
        let fileB = root.appendingPathComponent("B.swift")
        try Data("oldName one\noldName two\n".utf8).write(to: fileA)
        try Data("oldName three\n".utf8).write(to: fileB)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let model = WorkspaceModel(restoresPersistedRootsAtLaunch: false)
        let searchActor = ProjectSearchActor()
        let query = ProjectSearchQuery(text: "oldName")

        let initialSearch = await collectSearch(actor: searchActor, query: query, files: files)
        let groupA = try XCTUnwrap(initialSearch.groups.first(where: { $0.file.url == fileA.standardizedFileURL }))
        let secondMatchInA = try XCTUnwrap(groupA.matches.last)

        let singleMatchSummary = await model.replaceProjectMatches(
            query: query,
            replacement: "newName",
            scope: .singleMatch(file: groupA.file, match: secondMatchInA),
            expectedFingerprints: groupA.fingerprint.map { [groupA.file.url: $0] } ?? [:],
            searchActor: searchActor
        )
        XCTAssertEqual(singleMatchSummary.modifiedFileCount, 1)
        XCTAssertEqual(singleMatchSummary.replacedMatchCount, 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "oldName one\nnewName two\n")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "oldName three\n")

        let groupB = try XCTUnwrap(initialSearch.groups.first(where: { $0.file.url == fileB.standardizedFileURL }))
        let perFileSummary = await model.replaceProjectMatches(
            query: query,
            replacement: "renamedB",
            scope: .singleFile(groupB.file),
            expectedFingerprints: groupB.fingerprint.map { [groupB.file.url: $0] } ?? [:],
            searchActor: searchActor
        )
        XCTAssertEqual(perFileSummary.modifiedFileCount, 1)
        XCTAssertEqual(perFileSummary.replacedMatchCount, 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "oldName one\nnewName two\n")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "renamedB three\n")
    }

    func testProjectReplaceSynchronizesDirtyOpenTabsAndSkipsExternalIssueTabs() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let openDirtyFile = root.appendingPathComponent("OpenDirty.swift")
        let conflictTabFile = root.appendingPathComponent("ConflictTab.swift")
        let closedFile = root.appendingPathComponent("Closed.swift")

        try Data("let alpha = 1\n".utf8).write(to: openDirtyFile)
        try Data("let alpha = 2\n".utf8).write(to: conflictTabFile)
        try Data("let alpha = 3\n".utf8).write(to: closedFile)

        let model = WorkspaceModel(restoresPersistedRootsAtLaunch: false)
        let openedDirty = await model.openFile(at: openDirtyFile)
        let openedConflict = await model.openFile(at: conflictTabFile)
        XCTAssertTrue(openedDirty)
        XCTAssertTrue(openedConflict)

        let dirtyTab = try XCTUnwrap(model.tab(for: openDirtyFile))
        let conflictTab = try XCTUnwrap(model.tab(for: conflictTabFile))

        dirtyTab.text = "let alpha = 1\nlet unsavedEdit = true\n"
        XCTAssertTrue(dirtyTab.isDirty)
        let initialDocumentRevision = dirtyTab.documentRevision
        let initialProgrammaticRevision = dirtyTab.programmaticEditRevision

        conflictTab.externalDocumentState = .modifiedOnDisk

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])

        let summary = await model.replaceProjectMatches(
            query: ProjectSearchQuery(text: "alpha"),
            replacement: "beta",
            scope: .allFiles(files)
        )

        XCTAssertEqual(summary.modifiedOpenTabCount, 1)
        XCTAssertEqual(summary.modifiedClosedFileCount, 1)
        XCTAssertEqual(summary.modifiedFileCount, 2)
        XCTAssertEqual(summary.replacedMatchCount, 2)

        XCTAssertEqual(dirtyTab.text, "let beta = 1\nlet unsavedEdit = true\n")
        XCTAssertTrue(dirtyTab.isDirty)
        XCTAssertEqual(dirtyTab.documentRevision, initialDocumentRevision)
        XCTAssertEqual(dirtyTab.programmaticEditRevision, initialProgrammaticRevision + 1)
        XCTAssertEqual(try String(contentsOf: openDirtyFile, encoding: .utf8), "let alpha = 1\n")

        XCTAssertEqual(conflictTab.text, "let alpha = 2\n")
        XCTAssertEqual(summary.skippedFiles.count, 1)
        XCTAssertEqual(summary.skippedFiles.first?.fileURL, conflictTabFile.standardizedFileURL)
        XCTAssertEqual(summary.skippedFiles.first?.reason, .openTabHasExternalIssue(.modifiedOnDisk))

        XCTAssertEqual(try String(contentsOf: closedFile, encoding: .utf8), "let beta = 3\n")
    }

    func testProjectReplaceSkipsExternallyModifiedClosedFile() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let targetFile = root.appendingPathComponent("Target.swift")
        let untouchedFile = root.appendingPathComponent("Clean.swift")
        try Data("let target = 1\n".utf8).write(to: targetFile)
        try Data("let target = 2\n".utf8).write(to: untouchedFile)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])
        let searchActor = ProjectSearchActor()
        let query = ProjectSearchQuery(text: "target")

        let searchOutcome = await collectSearch(actor: searchActor, query: query, files: files)
        var fingerprints: [URL: FileFingerprint] = [:]
        for group in searchOutcome.groups {
            if let fp = group.fingerprint {
                fingerprints[group.file.url] = fp
            }
        }
        XCTAssertEqual(fingerprints.count, 2)

        let externalContent = "let target = 999 // externally modified content\n"
        try Data(externalContent.utf8).write(to: targetFile, options: .atomic)

        let model = WorkspaceModel(restoresPersistedRootsAtLaunch: false)
        let summary = await model.replaceProjectMatches(
            query: query,
            replacement: "updated",
            scope: .allFiles(files),
            expectedFingerprints: fingerprints,
            searchActor: searchActor
        )

        XCTAssertEqual(summary.modifiedClosedFileCount, 1)
        XCTAssertEqual(summary.replacedMatchCount, 1)
        XCTAssertEqual(summary.skippedFiles.count, 1)
        XCTAssertEqual(summary.skippedFiles.first?.fileURL, targetFile.standardizedFileURL)
        XCTAssertEqual(summary.skippedFiles.first?.reason, .externalConflict(.modifiedOnDisk))
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), externalContent)
        XCTAssertEqual(try String(contentsOf: untouchedFile, encoding: .utf8), "let updated = 2\n")
    }

    func testProjectReplaceExcludesOversizedBinaryNonUTF8AndSymlinkFiles() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let validFile = root.appendingPathComponent("valid.txt")
        let binaryFile = root.appendingPathComponent("binary.dat")
        let nonUTF8File = root.appendingPathComponent("latin1.txt")
        let largeFile = root.appendingPathComponent("large.txt")
        let symlinkTarget = root.appendingPathComponent("external.txt")
        let symlinkFile = root.appendingPathComponent("link.txt")

        let binaryData = Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x00, 0x01])
        let nonUTF8Data = Data([0xFF, 0xFE, 0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65])
        let largeContent = String(repeating: "needle\n", count: 400)

        try Data("needle here\n".utf8).write(to: validFile)
        try binaryData.write(to: binaryFile)
        try nonUTF8Data.write(to: nonUTF8File)
        try Data(largeContent.utf8).write(to: largeFile)
        try Data("needle via symlink\n".utf8).write(to: symlinkTarget)
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: symlinkTarget)

        let indexedFiles = [
            IndexedWorkspaceFile(url: validFile, rootURL: root, relativePath: "valid.txt", fileSize: 12),
            IndexedWorkspaceFile(url: binaryFile, rootURL: root, relativePath: "binary.dat", fileSize: binaryData.count),
            IndexedWorkspaceFile(url: nonUTF8File, rootURL: root, relativePath: "latin1.txt", fileSize: nonUTF8Data.count),
            IndexedWorkspaceFile(url: largeFile, rootURL: root, relativePath: "large.txt", fileSize: largeContent.utf8.count),
            IndexedWorkspaceFile(url: symlinkFile, rootURL: root, relativePath: "link.txt", fileSize: 19)
        ]

        let searchActor = ProjectSearchActor(maxDocumentBytes: 1_024)
        let outcome = await searchActor.replaceClosedFiles(
            query: ProjectSearchQuery(text: "needle"),
            replacement: "pin",
            files: indexedFiles
        )

        XCTAssertEqual(outcome.modifiedFileCount, 1)
        XCTAssertEqual(outcome.replacedMatchCount, 1)
        XCTAssertTrue(outcome.skippedFiles.isEmpty)
        XCTAssertEqual(try String(contentsOf: validFile, encoding: .utf8), "pin here\n")
        XCTAssertEqual(try Data(contentsOf: binaryFile), binaryData)
        XCTAssertEqual(try Data(contentsOf: nonUTF8File), nonUTF8Data)
        XCTAssertEqual(try String(contentsOf: largeFile, encoding: .utf8), largeContent)
        XCTAssertEqual(try String(contentsOf: symlinkTarget, encoding: .utf8), "needle via symlink\n")
    }

    func testProjectSearchStateReplaceAllGuardrailsAndRefresh() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.swift")
        try Data(Array(repeating: "match line", count: 12).joined(separator: "\n").utf8).write(to: fileA)

        let indexActor = WorkspaceFileIndexActor()
        let files = try await indexActor.rebuild(roots: [root])

        let state = ProjectSearchState(searchActor: ProjectSearchActor(), maxMatches: 5)
        XCTAssertFalse(state.canReplaceAll)

        state.queryText = "[unclosed"
        state.isRegularExpression = true
        state.runSearch(files: files, debounce: nil)
        await state.waitForSearchIdle()
        XCTAssertFalse(state.canReplaceAll)

        state.isRegularExpression = false
        state.queryText = "match"
        state.runSearch(files: files, debounce: nil)
        await state.waitForSearchIdle()
        XCTAssertTrue(state.isTruncated)
        XCTAssertFalse(state.canReplaceAll)

        state.includeGlob = "*.swift"
        XCTAssertTrue(state.canReplaceAll)
    }

    private struct SearchOutcome {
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
