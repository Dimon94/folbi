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
        try await GitTestSupport.waitUntil { model.gitHistory?.repositoryURL == repository.standardizedFileURL }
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

    func testGitOperationsRunOffMainThread() async throws {
        let repository = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: repository) }
        let hash = String(repeating: "a", count: 40)
        let lock = NSLock()
        var ranOnMainThread: [Bool] = []
        let reader = GitRepositoryReader { arguments in
            lock.lock()
            ranOnMainThread.append(Thread.isMainThread)
            lock.unlock()

            if arguments.contains("rev-parse") {
                return GitProcessResult(stdout: Data("\(repository.path)\n".utf8), exitCode: 0)
            }
            if arguments.contains("log") {
                let record = "\(hash)\0Author\0author@example.com\02026-08-24T10:00:00Z\0first\0"
                return GitProcessResult(stdout: Data(record.utf8), exitCode: 0)
            }
            if arguments.contains("--name-status") {
                return GitProcessResult(stdout: Data("A\0note.txt\0".utf8), exitCode: 0)
            }
            return GitProcessResult(stdout: Data("@@ -0,0 +1 @@\n+hello\n".utf8), exitCode: 0)
        }

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let workspace = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: reader
        )

        await workspace.openRootFolder(repository, presentsError: false)
        await workspace.waitForGitHistoryRefresh()
        let history = try XCTUnwrap(workspace.gitHistory)

        history.enterHistory()
        try await GitTestSupport.waitUntil { !history.isLoadingCommits }
        history.selectCommit(try XCTUnwrap(history.commits.first))
        try await GitTestSupport.waitUntil { !history.isLoadingChangedFiles }
        history.selectFile(try XCTUnwrap(history.changedFiles.first))
        try await GitTestSupport.waitUntil { !history.isLoadingPatch }

        lock.lock()
        let recorded = ranOnMainThread
        lock.unlock()
        XCTAssertEqual(recorded.count, 4)
        XCTAssertTrue(recorded.allSatisfy { !$0 })
    }

    func testRapidSelectCommitAndSelectFileCoalesceIntermediateRequests() async throws {
        let repository = URL(fileURLWithPath: "/tmp/folbi-coalesce-repo", isDirectory: true)
        let hash1 = String(repeating: "1", count: 40)
        let hash2 = String(repeating: "2", count: 40)
        let hash3 = String(repeating: "3", count: 40)
        let lock = NSLock()
        var diffTreeCalls: [[String]] = []
        let reader = GitRepositoryReader { arguments in
            if arguments.contains("diff-tree") {
                lock.lock()
                diffTreeCalls.append(arguments)
                lock.unlock()
            }
            if arguments.contains("--name-status") {
                return GitProcessResult(stdout: Data("A\0first.txt\0A\0second.txt\0A\0third.txt\0".utf8), exitCode: 0)
            }
            return GitProcessResult(stdout: Data("@@ -0,0 +1 @@\n+final\n".utf8), exitCode: 0)
        }

        let history = try XCTUnwrap(GitHistoryModel(
            repositoryURL: repository,
            pageSize: 10,
            reader: reader,
            selectionCoalescingDelay: .milliseconds(60)
        ))
        let c1 = GitCommit(hash: hash1, authorName: "A", authorEmail: "a@example.com", authorDate: Date(), subject: "1")
        let c2 = GitCommit(hash: hash2, authorName: "A", authorEmail: "a@example.com", authorDate: Date(), subject: "2")
        let c3 = GitCommit(hash: hash3, authorName: "A", authorEmail: "a@example.com", authorDate: Date(), subject: "3")

        history.selectCommit(c1)
        history.selectCommit(c2)
        history.selectCommit(c3)
        try await GitTestSupport.waitUntil { !history.isLoadingChangedFiles }

        lock.lock()
        let commitCalls = diffTreeCalls.filter { $0.contains("--name-status") }
        lock.unlock()
        XCTAssertEqual(commitCalls.count, 1)
        XCTAssertEqual(commitCalls.first?.last, hash3)

        let f1 = try XCTUnwrap(history.changedFiles.first { $0.path == "first.txt" })
        let f2 = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })
        let f3 = try XCTUnwrap(history.changedFiles.first { $0.path == "third.txt" })

        history.selectFile(f1)
        history.selectFile(f2)
        history.selectFile(f3)
        try await GitTestSupport.waitUntil { !history.isLoadingPatch }

        lock.lock()
        let patchCalls = diffTreeCalls.filter { $0.contains("-p") }
        lock.unlock()
        XCTAssertEqual(patchCalls.count, 1)
        XCTAssertEqual(patchCalls.first?.last, "third.txt")
        XCTAssertEqual(history.patchResult, .content("@@ -0,0 +1 @@\n+final\n"))
    }

    func testStaleWorkerCompletionsAreDiscarded() async throws {
        let repository = URL(fileURLWithPath: "/tmp/folbi-stale-repo", isDirectory: true)
        let hash1 = String(repeating: "1", count: 40)
        let hash2 = String(repeating: "2", count: 40)
        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let reader = GitRepositoryReader { arguments in
            if arguments.contains("--name-status") {
                if arguments.last == hash1 {
                    firstStarted.signal()
                    releaseFirst.wait()
                    return GitProcessResult(stdout: Data("A\0stale.txt\0".utf8), exitCode: 0)
                }
                return GitProcessResult(stdout: Data("A\0fresh.txt\0".utf8), exitCode: 0)
            }
            return GitProcessResult(stdout: Data(), exitCode: 0)
        }

        let history = try XCTUnwrap(GitHistoryModel(
            repositoryURL: repository,
            pageSize: 10,
            reader: reader,
            selectionCoalescingDelay: .zero
        ))
        let c1 = GitCommit(hash: hash1, authorName: "A", authorEmail: "a@example.com", authorDate: Date(), subject: "1")
        let c2 = GitCommit(hash: hash2, authorName: "A", authorEmail: "a@example.com", authorDate: Date(), subject: "2")

        history.selectCommit(c1)
        await Task.detached {
            firstStarted.wait()
        }.value

        history.selectCommit(c2)
        releaseFirst.signal()
        try await GitTestSupport.waitUntil { !history.isLoadingChangedFiles }

        XCTAssertEqual(history.selectedCommit, c2)
        XCTAssertEqual(history.changedFiles.map(\.path), ["fresh.txt"])
    }

    func testWorkspaceDiscardsStaleRootDiscoveryCompletion() async throws {
        let rootA = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let rootB = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let startedA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let reader = GitRepositoryReader { arguments in
            if arguments.contains(rootA.path) {
                startedA.signal()
                releaseA.wait()
                return GitProcessResult(stdout: Data("\(rootA.path)\n".utf8), exitCode: 0)
            }
            if arguments.contains(rootB.path) {
                return GitProcessResult(stdout: Data("\(rootB.path)\n".utf8), exitCode: 0)
            }
            return GitProcessResult(stdout: Data(), exitCode: 128)
        }

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let workspace = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: reader
        )

        XCTAssertTrue(workspace.addRootFolder(rootA, presentsError: false))
        await Task.detached {
            startedA.wait()
        }.value

        XCTAssertTrue(workspace.addRootFolder(rootB, presentsError: false))
        releaseA.signal()
        try await GitTestSupport.waitUntil { workspace.gitHistory?.repositoryURL == rootB }

        XCTAssertEqual(workspace.gitHistory?.repositoryURL, rootB)
    }

    func testLoadNextPageIgnoresDuplicateCallsWhileLoading() async throws {
        let repository = URL(fileURLWithPath: "/tmp/folbi-pagination-repo", isDirectory: true)
        let hash = String(repeating: "a", count: 40)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var logCalls = 0
        let reader = GitRepositoryReader { _ in
            lock.lock()
            logCalls += 1
            let currentCall = logCalls
            lock.unlock()
            if currentCall == 1 {
                started.signal()
                release.wait()
            }
            let record = "\(hash)\0Author\0author@example.com\02026-08-24T10:00:00Z\0commit\0"
            return GitProcessResult(stdout: Data(record.utf8), exitCode: 0)
        }

        let history = try XCTUnwrap(GitHistoryModel(
            repositoryURL: repository,
            pageSize: 1,
            reader: reader,
            selectionCoalescingDelay: .zero
        ))
        history.enterHistory()
        XCTAssertTrue(history.isLoadingCommits)
        await Task.detached {
            started.wait()
        }.value

        history.loadNextPage()
        history.loadNextPage()
        release.signal()
        try await GitTestSupport.waitUntil { !history.isLoadingCommits }

        lock.lock()
        let totalCalls = logCalls
        lock.unlock()
        XCTAssertEqual(totalCalls, 1)
        XCTAssertEqual(history.commits.count, 1)
    }

    func testMainActorDispatchDurationStaysUnderOneMillisecond() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        for index in 1...10 {
            try GitTestSupport.commitText("line \(index)\n", path: "note.txt", subject: "commit \(index)", in: repository)
        }

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository, pageSize: 5))
        let clock = ContinuousClock()

        let enterDuration = clock.measure {
            history.enterHistory()
        }
        XCTAssertLessThan(enterDuration, .milliseconds(1))
        try await GitTestSupport.waitUntil { !history.isLoadingCommits }
        XCTAssertEqual(history.commits.count, 5)

        let pageDuration = clock.measure {
            history.loadNextPage()
        }
        XCTAssertLessThan(pageDuration, .milliseconds(1))
        try await GitTestSupport.waitUntil { !history.isLoadingCommits }
        XCTAssertEqual(history.commits.count, 10)

        let targetCommit = try XCTUnwrap(history.commits.first)
        let selectCommitDuration = clock.measure {
            history.selectCommit(targetCommit)
        }
        XCTAssertLessThan(selectCommitDuration, .milliseconds(1))
        try await GitTestSupport.waitUntil { !history.isLoadingChangedFiles }
        XCTAssertEqual(history.changedFiles.map(\.path), ["note.txt"])

        let targetFile = try XCTUnwrap(history.changedFiles.first)
        let selectFileDuration = clock.measure {
            history.selectFile(targetFile)
        }
        XCTAssertLessThan(selectFileDuration, .milliseconds(1))
        try await GitTestSupport.waitUntil { !history.isLoadingPatch }
        guard case .content(let patchText) = history.patchResult else {
            return XCTFail("patch 应加载成功")
        }
        XCTAssertTrue(patchText.contains("note.txt"))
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

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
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

        let history = try XCTUnwrap(GitHistoryModel(rootFolderURL: repository, pageSize: 10))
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
        releaseFirst.signal()
        await history.waitForPendingTasks()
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

    func testWorkspaceRefreshGitHistoryRunsOffMainActorAndDiscardsStaleRootSwitch() async throws {
        let repoA = try GitTestSupport.makeRepository()
        let repoB = try GitTestSupport.makeRepository()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }

        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var ranOffMainThread: [Bool] = []
        let repoAPath = repoA.resolvingSymlinksInPath().path

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("rev-parse") {
                lock.lock()
                ranOffMainThread.append(!Thread.isMainThread)
                lock.unlock()
                if arguments.contains(repoAPath) {
                    firstStarted.signal()
                    _ = releaseFirst.wait(timeout: .now() + 2)
                }
            }
            return try GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: reader
        )

        XCTAssertTrue(model.addRootFolder(repoA, presentsError: false))
        let waitResult = await Task.detached {
            firstStarted.wait(timeout: .now() + 2)
        }.value
        XCTAssertEqual(waitResult, .success)

        XCTAssertTrue(model.addRootFolder(repoB, presentsError: false))
        await model.waitForGitHistoryRefresh()
        releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(
            model.gitHistory?.repositoryURL.resolvingSymlinksInPath(),
            repoB.resolvingSymlinksInPath()
        )
        XCTAssertEqual(model.treeSelectionURL, repoB.resolvingSymlinksInPath())

        lock.lock()
        let offMainFlags = ranOffMainThread
        lock.unlock()
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testLoadingStatesToggleDuringAsyncHistoryReadsAndClearOnCompletion() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)

        let logStarted = DispatchSemaphore(value: 0)
        let releaseLog = DispatchSemaphore(value: 0)
        let filesStarted = DispatchSemaphore(value: 0)
        let releaseFiles = DispatchSemaphore(value: 0)
        let patchStarted = DispatchSemaphore(value: 0)
        let releasePatch = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var logInvocationCount = 0

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("log") {
                lock.lock()
                logInvocationCount += 1
                lock.unlock()
                logStarted.signal()
                _ = releaseLog.wait(timeout: .now() + 2)
            } else if arguments.contains("--name-status") {
                filesStarted.signal()
                _ = releaseFiles.wait(timeout: .now() + 2)
            } else if arguments.contains("-p") {
                patchStarted.signal()
                _ = releasePatch.wait(timeout: .now() + 2)
            }
            return try GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository, pageSize: 1, reader: reader))
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertFalse(history.isLoadingChangedFiles)
        XCTAssertFalse(history.isLoadingPatch)

        history.enterHistory()
        XCTAssertTrue(history.isLoadingCommits)
        history.loadNextPage()
        let logWait = await Task.detached { logStarted.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(logWait, .success)
        releaseLog.signal()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertEqual(history.commits.count, 1)

        lock.lock()
        let logCalls = logInvocationCount
        lock.unlock()
        XCTAssertEqual(logCalls, 1)

        let commit = try XCTUnwrap(history.commits.first)
        history.selectCommit(commit)
        XCTAssertTrue(history.isLoadingChangedFiles)
        let filesWait = await Task.detached { filesStarted.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(filesWait, .success)
        releaseFiles.signal()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingChangedFiles)
        let file = try XCTUnwrap(history.changedFiles.first)

        history.selectFile(file)
        XCTAssertTrue(history.isLoadingPatch)
        let patchWait = await Task.detached { patchStarted.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(patchWait, .success)
        releasePatch.signal()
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
