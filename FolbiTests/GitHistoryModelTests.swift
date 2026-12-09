import XCTest
@testable import Folbi

@MainActor
final class GitHistoryModelTests: XCTestCase {
    func testWorkspaceRebuildsGitHistoryForRepositoryAndClearsItForNonRepository() async throws {
        let repository = try GitTestSupport.makeRepository()
        let nonRepository = try GitTestSupport.makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: repository)
            try? FileManager.default.removeItem(at: nonRepository)
        }
        let child = repository.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))

        await model.openRootFolder(child)
        XCTAssertEqual(model.roots.map(\.url), [child.standardizedFileURL])
        XCTAssertEqual(model.gitHistory?.repositoryURL, repository.standardizedFileURL)

        await model.openRootFolder(nonRepository)
        XCTAssertEqual(model.roots.map(\.url), [nonRepository.standardizedFileURL])
        XCTAssertNil(model.gitHistory)
    }

    func testEnteringHistoryResetsBrowsingStateAndLoadsLatestFirstPage() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)
        try GitTestSupport.commitText("three\n", path: "note.txt", subject: "third", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 2))
        history.enterHistory()
        await history.waitForPendingTasks()
        XCTAssertEqual(history.commits.map(\.subject), ["third", "second"])
        XCTAssertTrue(history.hasMoreCommits)

        history.loadNextPage()
        await history.waitForPendingTasks()
        XCTAssertEqual(history.commits.map(\.subject), ["third", "second", "first"])
        XCTAssertFalse(history.hasMoreCommits)
        history.selectCommit(history.commits[0])
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first))
        await history.waitForPendingTasks()
        XCTAssertNotNil(history.selectedCommit)
        XCTAssertNotNil(history.selectedFile)

        try GitTestSupport.commitText("four\n", path: "note.txt", subject: "fourth", in: repository)
        history.enterHistory()
        await history.waitForPendingTasks()

        XCTAssertEqual(history.commits.map(\.subject), ["fourth", "third"])
        XCTAssertNil(history.selectedCommit)
        XCTAssertNil(history.selectedFile)
        XCTAssertEqual(history.changedFiles, [])
        XCTAssertNil(history.patchResult)
    }

    func testSelectingCommitLoadsRootChangesAndSelectingFileLoadsOnlyItsPatch() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("note\n".utf8).write(to: repository.appendingPathComponent("note.txt"))
        try Data("other\n".utf8).write(to: repository.appendingPathComponent("other.txt"))
        try Data("old\n".utf8).write(to: repository.appendingPathComponent("old.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)
        try Data("changed\n".utf8).write(to: repository.appendingPathComponent("note.txt"))
        try FileManager.default.removeItem(at: repository.appendingPathComponent("other.txt"))
        try GitTestSupport.runGit(["mv", "old.txt", "renamed.txt"], in: repository)
        try GitTestSupport.commitAll(subject: "changed", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "root", in: history.commits))
        await history.waitForPendingTasks()

        XCTAssertEqual(Set(history.changedFiles.map(\.status)), [.added])
        XCTAssertEqual(Set(history.changedFiles.map(\.path)), ["note.txt", "old.txt", "other.txt"])

        history.selectCommit(try commit(subject: "changed", in: history.commits))
        await history.waitForPendingTasks()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: history.changedFiles.map { ($0.path, $0.status) }),
            [
                "note.txt": .modified,
                "other.txt": .deleted,
                "renamed.txt": .renamed,
            ]
        )
        XCTAssertEqual(
            history.changedFiles.first { $0.path == "renamed.txt" }?.previousPath,
            "old.txt"
        )

        let note = try XCTUnwrap(history.changedFiles.first { $0.path == "note.txt" })
        history.selectFile(note)
        await history.waitForPendingTasks()
        guard case .content(let text) = history.patchResult else {
            return XCTFail("文本文件应返回正常 patch")
        }
        XCTAssertTrue(text.contains("note.txt"))
        XCTAssertFalse(text.contains("other.txt"))
    }

    func testPatchResultClassifiesBinaryOversizeMergeAndPreservesContentOnFailure() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("root\n".utf8).write(to: repository.appendingPathComponent("root.txt"))
        try Data("second\n".utf8).write(to: repository.appendingPathComponent("second.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        try Data([0, 1, 2, 3]).write(to: repository.appendingPathComponent("binary.dat"))
        try GitTestSupport.commitAll(subject: "binary", in: repository)

        let oversized = Data(repeating: 0x61, count: 1_048_577)
        try oversized.write(to: repository.appendingPathComponent("large.txt"))
        try GitTestSupport.commitAll(subject: "large", in: repository)

        let mainBranch = try GitTestSupport.gitOutput(["branch", "--show-current"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try GitTestSupport.runGit(["switch", "-q", "-c", "side"], in: repository)
        try GitTestSupport.commitText("side\n", path: "side.txt", subject: "side", in: repository)
        try GitTestSupport.runGit(["switch", "-q", mainBranch], in: repository)
        try GitTestSupport.commitText("main\n", path: "main.txt", subject: "main", in: repository)
        try GitTestSupport.runGit(["merge", "-q", "--no-ff", "side", "-m", "merge"], in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()

        history.selectCommit(try commit(subject: "binary", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "binary.dat" }))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .binary)

        history.selectCommit(try commit(subject: "large", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "large.txt" }))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .exceedsLimit)

        history.selectCommit(try commit(subject: "merge", in: history.commits))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.changedFiles, [])
        XCTAssertEqual(history.patchResult, .mergeCommit)

        history.selectCommit(try commit(subject: "root", in: history.commits))
        await history.waitForPendingTasks()
        let rootFile = try XCTUnwrap(history.changedFiles.first { $0.path == "root.txt" })
        let secondFile = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })
        history.selectFile(rootFile)
        await history.waitForPendingTasks()
        guard case .content(let retainedText) = history.patchResult else {
            return XCTFail("前置 patch 应加载成功")
        }

        try FileManager.default.moveItem(
            at: repository.appendingPathComponent(".git"),
            to: repository.appendingPathComponent(".git-disabled")
        )
        history.selectFile(secondFile)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .failure(.notRepository, retainedContent: retainedText))

        let retainedChanges = history.changedFiles
        history.selectCommit(try commit(subject: "root", in: history.commits))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.changedFiles, retainedChanges)
        XCTAssertEqual(history.changedFilesError, .notRepository)
    }

    func testSelectFileRespectsExactOneMiBBoundaryAndSkipsInvalidUTF8WhenOversized() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let limit = GitHistoryModel.maximumPatchBytes
        let reader = GitRepositoryReader()

        var probeData = Data(repeating: 0x61, count: 1_048_000)
        probeData.append(0x0A)
        try probeData.write(to: repository.appendingPathComponent("a.txt"))
        try GitTestSupport.commitAll(subject: "probe", in: repository)
        let probeHash = try GitTestSupport.gitOutput(["rev-parse", "HEAD"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let overhead = try reader.patch(of: probeHash, path: "a.txt", in: repository).text.utf8.count - probeData.count

        var exactData = Data(repeating: 0x61, count: limit - overhead - 1)
        exactData.append(0x0A)
        try exactData.write(to: repository.appendingPathComponent("b.txt"))
        try GitTestSupport.commitAll(subject: "exact", in: repository)

        var overData = Data(repeating: 0x61, count: limit + 1 - overhead - 1)
        overData.append(0x0A)
        try overData.write(to: repository.appendingPathComponent("c.txt"))
        try GitTestSupport.commitAll(subject: "over", in: repository)

        let oversizedInvalidUTF8 = Data(repeating: 0xFF, count: limit + 1)
        try oversizedInvalidUTF8.write(to: repository.appendingPathComponent("invalid.txt"))
        try GitTestSupport.commitAll(subject: "invalid", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()

        history.selectCommit(try commit(subject: "exact", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "b.txt" }))
        await history.waitForPendingTasks()
        guard case .content(let exactText) = history.patchResult else {
            return XCTFail("1 MiB 边界内 patch 应正常返回")
        }
        XCTAssertEqual(exactText.utf8.count, limit)

        history.selectCommit(try commit(subject: "over", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "c.txt" }))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .exceedsLimit)

        history.selectCommit(try commit(subject: "invalid", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "invalid.txt" }))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .exceedsLimit)
    }

    func testSelectFileLazyBinaryScanMatchesOnlyCompleteBinaryMarkerLines() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let misleadingText = "Binary files a/fake and b/fake\na/fake and b/fake differ\n"
        try GitTestSupport.commitText(misleadingText, path: "text.txt", subject: "text", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "text", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "text.txt" }))
        await history.waitForPendingTasks()

        guard case .content(let patchText) = history.patchResult else {
            return XCTFail("不完整二进制标记行不应被误判为二进制")
        }
        XCTAssertTrue(patchText.contains("+Binary files a/fake and b/fake"))
    }

    func testMeasureSelectFilePerformanceForSixteenMiBTextFile() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let line = Data(repeating: 0x61, count: 63) + Data([0x0A])
        var payload = Data()
        payload.reserveCapacity(16 * 1_048_576)
        for _ in 0..<(16 * 16_384) {
            payload.append(line)
        }
        try payload.write(to: repository.appendingPathComponent("sixteen-mib.txt"))
        try GitTestSupport.commitAll(subject: "sixteen-mib", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "sixteen-mib", in: history.commits))
        await history.waitForPendingTasks()
        let file = try XCTUnwrap(history.changedFiles.first { $0.path == "sixteen-mib.txt" })

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let done = expectation(description: "selectFile")
            Task { @MainActor in
                history.selectFile(nil)
                history.selectFile(file)
                await history.waitForPendingTasks()
                done.fulfill()
            }
            wait(for: [done], timeout: 30)
        }
        XCTAssertEqual(history.patchResult, .exceedsLimit)
    }

    func testMeasureSelectFilePerformanceForNineHundredKiBTextFile() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let line = Data(repeating: 0x62, count: 63) + Data([0x0A])
        var payload = Data()
        payload.reserveCapacity(900 * 1_024)
        for _ in 0..<(900 * 16) {
            payload.append(line)
        }
        try payload.write(to: repository.appendingPathComponent("nine-hundred-kib.txt"))
        try GitTestSupport.commitAll(subject: "nine-hundred-kib", in: repository)

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "nine-hundred-kib", in: history.commits))
        await history.waitForPendingTasks()
        let file = try XCTUnwrap(history.changedFiles.first { $0.path == "nine-hundred-kib.txt" })

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let done = expectation(description: "selectFile")
            Task { @MainActor in
                history.selectFile(nil)
                history.selectFile(file)
                await history.waitForPendingTasks()
                done.fulfill()
            }
            wait(for: [done], timeout: 30)
        }
        guard case .content(let text) = history.patchResult else {
            return XCTFail("900 KiB 文本文件应返回正常 patch")
        }
        XCTAssertFalse(text.isEmpty)
    }

    func testSubprocessExecutionRunsOffMainActorAndDiscardsStaleFileSelection() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("first\n".utf8).write(to: repository.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: repository.appendingPathComponent("second.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var ranOffMainThread: [Bool] = []

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            let isPatch = arguments.contains("-p")
            let isLog = arguments.contains("log")
            let isNameStatus = arguments.contains("--name-status")
            if isLog || isNameStatus || isPatch {
                lock.lock()
                ranOffMainThread.append(!Thread.isMainThread)
                lock.unlock()
            }
            if isPatch && arguments.last == "first.txt" {
                firstStarted.signal()
                _ = releaseFirst.wait(timeout: .now() + 2)
                return GitProcessResult(stdout: Data("stale first patch\n".utf8), exitCode: 0)
            }
            return try GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, reader: reader))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try XCTUnwrap(history.commits.first))
        await history.waitForPendingTasks()

        let firstFile = try XCTUnwrap(history.changedFiles.first { $0.path == "first.txt" })
        let secondFile = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })

        history.selectFile(firstFile)
        let waitResult = await Task.detached {
            firstStarted.wait(timeout: .now() + 2)
        }.value
        XCTAssertEqual(waitResult, .success)

        history.selectFile(secondFile)
        await history.waitForPendingTasks()
        releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(history.selectedFile, secondFile)
        guard case .content(let text) = history.patchResult else {
            return XCTFail("第二次选择的文件应返回正常 patch")
        }
        XCTAssertTrue(text.contains("second.txt"))
        XCTAssertFalse(text.contains("stale first patch"))

        lock.lock()
        let offMainFlags = ranOffMainThread
        lock.unlock()
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    private func commit(subject: String, in commits: [GitCommit]) throws -> GitCommit {
        try XCTUnwrap(commits.first { $0.subject == subject })
    }
}
