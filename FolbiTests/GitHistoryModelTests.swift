import XCTest
@testable import Folbi

@MainActor
final class GitHistoryModelTests: XCTestCase {
    func testWorkspaceRebuildsGitHistoryForRepositoryAndClearsItForNonRepository() async throws {
        let repository = try GitTestSupport.makeRepository()
        let nonRepository = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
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
        await model.waitForGitHistoryRefresh()
        XCTAssertEqual(model.roots.map(\.url), [child.standardizedFileURL])
        try await GitTestSupport.waitUntil {
            model.gitHistory?.repositoryURL == repository.standardizedFileURL
        }
        XCTAssertEqual(model.gitHistory?.repositoryURL, repository.standardizedFileURL)

        await model.openRootFolder(nonRepository)
        await model.waitForGitHistoryRefresh()
        XCTAssertEqual(model.roots.map(\.url), [nonRepository.standardizedFileURL])
        XCTAssertNil(model.gitHistory)
    }

    func testEnteringHistoryResetsBrowsingStateAndLoadsLatestFirstPage() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)
        try GitTestSupport.commitText("three\n", path: "note.txt", subject: "third", in: repository)

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 2)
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

        let history = GitHistoryModel(repositoryURL: repository)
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

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 10)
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

    func testRapidSelectCommitAndSelectFileDiscardStaleResults() async throws {
        let firstHash = String(repeating: "a", count: 40)
        let secondHash = String(repeating: "b", count: 40)
        let commitA = GitCommit(hash: firstHash, authorName: "A", authorEmail: "a@e.com", authorDate: Date(), subject: "A")
        let commitB = GitCommit(hash: secondHash, authorName: "B", authorEmail: "b@e.com", authorDate: Date(), subject: "B")
        let fileA = GitFileChange(status: .modified, path: "a.txt")
        let fileB = GitFileChange(status: .modified, path: "b.txt")

        let reader = GitRepositoryReader { arguments in
            if arguments.contains("--name-status") {
                if arguments.last == firstHash {
                    try await Task.sleep(for: .milliseconds(120))
                    return GitProcessResult(stdout: Data("M\0a.txt\0".utf8), exitCode: 0)
                }
                try await Task.sleep(for: .milliseconds(10))
                return GitProcessResult(stdout: Data("M\0b.txt\0".utf8), exitCode: 0)
            }
            if arguments.contains("-p") {
                if arguments.last == "a.txt" {
                    try await Task.sleep(for: .milliseconds(120))
                    return GitProcessResult(stdout: Data("@@ -1 +1 @@\n-oldA\n+newA\n".utf8), exitCode: 0)
                }
                try await Task.sleep(for: .milliseconds(10))
                return GitProcessResult(stdout: Data("@@ -1 +1 @@\n-oldB\n+newB\n".utf8), exitCode: 0)
            }
            return GitProcessResult(stdout: Data(), exitCode: 0)
        }

        let history = GitHistoryModel(repositoryURL: URL(fileURLWithPath: "/tmp/repo"), reader: reader)
        history.selectCommit(commitA)
        history.selectCommit(commitB)
        await history.waitForPendingTasks()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(history.selectedCommit, commitB)
        XCTAssertEqual(history.changedFiles, [fileB])

        history.selectFile(fileA)
        history.selectFile(fileB)
        await history.waitForPendingTasks()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(history.selectedFile, fileB)
        XCTAssertEqual(history.patchResult, .content("@@ -1 +1 @@\n-oldB\n+newB\n"))
    }

    func testOverlappingLoadNextPageAvoidsDuplicateCommits() async throws {
        let counter = InvocationCounter()
        let firstHash = String(repeating: "1", count: 40)
        let secondHash = String(repeating: "2", count: 40)
        let pageData = Data(
            "\(firstHash)\0Alice\0a@e.com\02026-08-24T10:00:00Z\0first\0\(secondHash)\0Bob\0b@e.com\02026-08-24T11:00:00Z\0second\0".utf8
        )

        let reader = GitRepositoryReader { _ in
            await counter.increment()
            try await Task.sleep(for: .milliseconds(60))
            return GitProcessResult(stdout: pageData, exitCode: 0)
        }

        let history = GitHistoryModel(
            repositoryURL: URL(fileURLWithPath: "/tmp/repo"),
            reader: reader,
            pageSize: 2
        )
        history.loadNextPage()
        history.loadNextPage()
        XCTAssertTrue(history.isLoadingCommits)

        await history.waitForPendingTasks()
        let invocations = await counter.value
        XCTAssertEqual(invocations, 1)
        XCTAssertEqual(history.commits.map(\.hash), [firstHash, secondHash])
    }

    func testMainActorCallsReturnImmediatelyWhenExecutorDelays() async throws {
        let tempDir = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suiteName = "GitHistoryModelTests.NonBlocking.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let commitHash = String(repeating: "c", count: 40)
        let logPayload = Data("\(commitHash)\0Alice\0a@e.com\02026-08-24T10:00:00Z\0delayed\0".utf8)
        let filesPayload = Data("M\0note.txt\0".utf8)
        let patchPayload = Data("@@ -1 +1 @@\n-a\n+b\n".utf8)
        let repoPathPayload = Data("\(tempDir.path)\n".utf8)

        let delayedReader = GitRepositoryReader { arguments in
            try await Task.sleep(for: .milliseconds(100))
            if arguments.contains("rev-parse") {
                return GitProcessResult(stdout: repoPathPayload, exitCode: 0)
            }
            if arguments.contains("log") {
                return GitProcessResult(stdout: logPayload, exitCode: 0)
            }
            if arguments.contains("--name-status") {
                return GitProcessResult(stdout: filesPayload, exitCode: 0)
            }
            return GitProcessResult(stdout: patchPayload, exitCode: 0)
        }

        let clock = ContinuousClock()
        let workspace = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: delayedReader
        )

        let openStart = clock.now
        _ = await workspace.openRootFolder(tempDir, presentsError: false)
        XCTAssertLessThan(clock.now - openStart, .milliseconds(50))

        try await GitTestSupport.waitUntil { workspace.gitHistory != nil }
        let history = try XCTUnwrap(workspace.gitHistory)

        let enterStart = clock.now
        history.enterHistory()
        XCTAssertLessThan(clock.now - enterStart, .milliseconds(50))
        await history.waitForPendingTasks()
        let firstCommit = try XCTUnwrap(history.commits.first)

        let commitStart = clock.now
        history.selectCommit(firstCommit)
        XCTAssertLessThan(clock.now - commitStart, .milliseconds(50))
        await history.waitForPendingTasks()
        let firstFile = try XCTUnwrap(history.changedFiles.first)

        let fileStart = clock.now
        history.selectFile(firstFile)
        XCTAssertLessThan(clock.now - fileStart, .milliseconds(50))
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .content("@@ -1 +1 @@\n-a\n+b\n"))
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
        let overhead = try await reader.patch(of: probeHash, path: "a.txt", in: repository).text.utf8.count - probeData.count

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

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 10)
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

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 10)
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

    func testSelectFileRejectsSixteenMiBTextFile() async throws {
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

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 10)
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "sixteen-mib", in: history.commits))
        await history.waitForPendingTasks()
        let file = try XCTUnwrap(history.changedFiles.first { $0.path == "sixteen-mib.txt" })

        history.selectFile(file)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .exceedsLimit)
    }

    func testSelectFileLoadsNineHundredKiBTextFile() async throws {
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

        let history = GitHistoryModel(repositoryURL: repository, pageSize: 10)
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "nine-hundred-kib", in: history.commits))
        await history.waitForPendingTasks()
        let file = try XCTUnwrap(history.changedFiles.first { $0.path == "nine-hundred-kib.txt" })

        history.selectFile(file)
        await history.waitForPendingTasks()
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

        let firstStarted = AsyncSignal()
        let releaseFirst = AsyncSignal()
        let threadRecorder = OffMainThreadRecorder()

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            let isPatch = arguments.contains("-p")
            let isLog = arguments.contains("log")
            let isNameStatus = arguments.contains("--name-status")
            if isLog || isNameStatus || isPatch {
                await threadRecorder.record(!isOnMainThread())
            }
            if isPatch && arguments.last == "first.txt" {
                await firstStarted.signal()
                await releaseFirst.wait()
                return GitProcessResult(stdout: Data("stale first patch\n".utf8), exitCode: 0)
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = GitHistoryModel(repositoryURL: repository, reader: reader)
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try XCTUnwrap(history.commits.first))
        await history.waitForPendingTasks()

        let firstFile = try XCTUnwrap(history.changedFiles.first { $0.path == "first.txt" })
        let secondFile = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })

        history.selectFile(firstFile)
        await firstStarted.wait()

        history.selectFile(secondFile)
        await history.waitForPendingTasks()
        await releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(history.selectedFile, secondFile)
        guard case .content(let text) = history.patchResult else {
            return XCTFail("第二次选择的文件应返回正常 patch")
        }
        XCTAssertTrue(text.contains("second.txt"))
        XCTAssertFalse(text.contains("stale first patch"))

        let offMainFlags = await threadRecorder.flags
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testWorkspaceRefreshGitHistoryRunsOffMainActorAndDiscardsStaleRootSwitch() async throws {
        let repoA = try GitTestSupport.makeRepository()
        let repoB = try GitTestSupport.makeRepository()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }

        let firstStarted = AsyncSignal()
        let releaseFirst = AsyncSignal()
        let threadRecorder = OffMainThreadRecorder()
        let repoAPath = repoA.resolvingSymlinksInPath().path

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("rev-parse") {
                await threadRecorder.record(!isOnMainThread())
                if arguments.contains(repoAPath) {
                    await firstStarted.signal()
                    await releaseFirst.wait()
                }
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: reader
        )

        XCTAssertTrue(model.addRootFolder(repoA, presentsError: false))
        await firstStarted.wait()

        XCTAssertTrue(model.addRootFolder(repoB, presentsError: false))
        await model.waitForGitHistoryRefresh()
        await releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(
            model.gitHistory?.repositoryURL.resolvingSymlinksInPath(),
            repoB.resolvingSymlinksInPath()
        )
        XCTAssertEqual(model.treeSelectionURL, repoB.resolvingSymlinksInPath())

        let offMainFlags = await threadRecorder.flags
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testLoadingStatesToggleDuringAsyncHistoryReadsAndClearOnCompletion() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)

        let logStarted = AsyncSignal()
        let releaseLog = AsyncSignal()
        let filesStarted = AsyncSignal()
        let releaseFiles = AsyncSignal()
        let patchStarted = AsyncSignal()
        let releasePatch = AsyncSignal()
        let logCounter = InvocationCounter()

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("log") {
                await logCounter.increment()
                await logStarted.signal()
                await releaseLog.wait()
            } else if arguments.contains("--name-status") {
                await filesStarted.signal()
                await releaseFiles.wait()
            } else if arguments.contains("-p") {
                await patchStarted.signal()
                await releasePatch.wait()
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = GitHistoryModel(repositoryURL: repository, reader: reader, pageSize: 1)
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertFalse(history.isLoadingChangedFiles)
        XCTAssertFalse(history.isLoadingPatch)

        history.enterHistory()
        XCTAssertTrue(history.isLoadingCommits)
        history.loadNextPage()
        await logStarted.wait()
        await releaseLog.signal()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertEqual(history.commits.count, 1)

        let logCalls = await logCounter.value
        XCTAssertEqual(logCalls, 1)

        let commit = try XCTUnwrap(history.commits.first)
        history.selectCommit(commit)
        XCTAssertTrue(history.isLoadingChangedFiles)
        await filesStarted.wait()
        await releaseFiles.signal()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingChangedFiles)
        let file = try XCTUnwrap(history.changedFiles.first)

        history.selectFile(file)
        XCTAssertTrue(history.isLoadingPatch)
        await patchStarted.wait()
        await releasePatch.signal()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingPatch)
        if case .content = history.patchResult {
        } else {
            XCTFail("加载完成后应返回正常 patch")
        }
    }

    private func commit(subject: String, in commits: [GitCommit]) throws -> GitCommit {
        try XCTUnwrap(commits.first { $0.subject == subject })
    }
}

private actor InvocationCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor OffMainThreadRecorder {
    private(set) var flags: [Bool] = []

    func record(_ isOffMain: Bool) {
        flags.append(isOffMain)
    }
}

private actor AsyncSignal {
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        isSignaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if isSignaled { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}
