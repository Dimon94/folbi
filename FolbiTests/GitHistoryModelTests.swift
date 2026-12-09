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
        await model.waitForGitHistoryDiscovery()
        XCTAssertEqual(model.roots.map(\.url), [child.standardizedFileURL])
        XCTAssertEqual(model.gitHistory?.repositoryURL, repository.standardizedFileURL)

        await model.openRootFolder(nonRepository)
        await model.waitForGitHistoryDiscovery()
        XCTAssertEqual(model.roots.map(\.url), [nonRepository.standardizedFileURL])
        XCTAssertNil(model.gitHistory)
    }

    func testEnteringHistoryResetsBrowsingStateAndLoadsLatestFirstPage() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)
        try GitTestSupport.commitText("three\n", path: "note.txt", subject: "third", in: repository)

        let createdHistory = await GitHistoryModel(rootFolderURL: repository, pageSize: 2)
        let history = try XCTUnwrap(createdHistory)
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

        let createdHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(createdHistory)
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

        let createdHistory = await GitHistoryModel(rootFolderURL: repository, pageSize: 10)
        let history = try XCTUnwrap(createdHistory)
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

    func testSubprocessExecutionRunsOffMainActorAndDiscardsStaleFileSelection() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("first\n".utf8).write(to: repository.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: repository.appendingPathComponent("second.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        let started = AsyncStream<Void>.makeStream()
        let releaseFirst = AsyncStream<Void>.makeStream()
        let ranOffMainThread = LockedBox<[Bool]>([])

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            let isPatch = arguments.contains("-p")
            let isLog = arguments.contains("log")
            let isNameStatus = arguments.contains("--name-status")
            if isLog || isNameStatus || isPatch {
                ranOffMainThread.withValue { $0.append(!Thread.isMainThread) }
            }
            if isPatch && arguments.last == "first.txt" {
                started.continuation.yield()
                for await _ in releaseFirst.stream {
                    break
                }
                return GitProcessResult(stdout: Data("stale first patch\n".utf8), exitCode: 0)
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let createdHistory = await GitHistoryModel(rootFolderURL: repository, reader: reader)
        let history = try XCTUnwrap(createdHistory)
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try XCTUnwrap(history.commits.first))
        await history.waitForPendingTasks()

        let firstFile = try XCTUnwrap(history.changedFiles.first { $0.path == "first.txt" })
        let secondFile = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })

        history.selectFile(firstFile)
        for await _ in started.stream {
            break
        }
        XCTAssertTrue(history.isLoadingPatch)

        history.selectFile(secondFile)
        await history.waitForPendingTasks()
        releaseFirst.continuation.yield()
        releaseFirst.continuation.finish()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(history.isLoadingPatch)
        XCTAssertEqual(history.selectedFile, secondFile)
        guard case .content(let text) = history.patchResult else {
            return XCTFail("第二次选择的文件应返回正常 patch")
        }
        XCTAssertTrue(text.contains("second.txt"))
        XCTAssertFalse(text.contains("stale first patch"))

        let offMainFlags = ranOffMainThread.value
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testNewlyInitializedEmptyRepositoryDisplaysZeroCommitsWithoutError() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let createdHistory = await GitHistoryModel(rootFolderURL: repository)
        let history = try XCTUnwrap(createdHistory)
        history.enterHistory()
        await history.waitForPendingTasks()

        XCTAssertEqual(history.commits, [])
        XCTAssertFalse(history.hasMoreCommits)
        XCTAssertNil(history.commitsError)
        XCTAssertFalse(history.isLoadingCommits)
    }

    func testRapidRootSwitchesCancelSupersededDiscoveryAndIgnoreStaleResults() async throws {
        let repoA = try GitTestSupport.makeRepository()
        let repoB = try GitTestSupport.makeRepository()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }

        let startedA = AsyncStream<Void>.makeStream()
        let releaseA = AsyncStream<Void>.makeStream()
        let cancelledA = LockedBox(false)
        let ranOffMain = LockedBox<[Bool]>([])

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            ranOffMain.withValue { $0.append(!Thread.isMainThread) }
            if arguments.contains("rev-parse"), arguments.contains(repoA.path) {
                startedA.continuation.yield()
                await withTaskCancellationHandler {
                    for await _ in releaseA.stream {
                        break
                    }
                } onCancel: {
                    cancelledA.set(true)
                    releaseA.continuation.finish()
                }
                return GitProcessResult(stdout: Data((repoA.path + "\n").utf8), exitCode: 0)
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let suiteName = "GitHistoryModelTests.RapidRoot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitReader: reader
        )

        let openedA = await model.openRootFolder(repoA, presentsError: false)
        XCTAssertTrue(openedA)
        for await _ in startedA.stream {
            break
        }

        let openedB = await model.openRootFolder(repoB, presentsError: false)
        XCTAssertTrue(openedB)
        await model.waitForGitHistoryDiscovery()
        releaseA.continuation.yield()
        releaseA.continuation.finish()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(cancelledA.value)
        XCTAssertEqual(model.gitHistory?.repositoryURL, repoB.standardizedFileURL)
        XCTAssertTrue(ranOffMain.value.allSatisfy { $0 })
    }

    func testRapidCommitSwitchesAndDuplicatePaginationCancelSupersededTasksAndTrackLoadingFlags() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "first.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "second.txt", subject: "second", in: repository)

        let logStarted = AsyncStream<Void>.makeStream()
        let releaseLog = AsyncStream<Void>.makeStream()
        let logCallCount = LockedBox(0)
        let firstCommitStarted = AsyncStream<Void>.makeStream()
        let releaseFirstCommit = AsyncStream<Void>.makeStream()
        let firstCommitHash = LockedBox<String?>(nil)

        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("log") {
                let count = logCallCount.withValue { current -> Int in
                    current += 1
                    return current
                }
                if count == 1 {
                    logStarted.continuation.yield()
                    for await _ in releaseLog.stream {
                        break
                    }
                }
            }
            if arguments.contains("--name-status"),
               let targetHash = firstCommitHash.value,
               arguments.contains(targetHash) {
                firstCommitStarted.continuation.yield()
                for await _ in releaseFirstCommit.stream {
                    break
                }
                return GitProcessResult(stdout: Data("A\0stale.txt\0".utf8), exitCode: 0)
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository, pageSize: 2, reader: reader))
        history.enterHistory()
        for await _ in logStarted.stream {
            break
        }
        XCTAssertTrue(history.isLoadingCommits)
        history.loadNextPage()
        history.loadNextPage()
        XCTAssertEqual(logCallCount.value, 1)

        releaseLog.continuation.yield()
        releaseLog.continuation.finish()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertEqual(history.commits.count, 2)

        let firstCommit = try commit(subject: "first", in: history.commits)
        let secondCommit = try commit(subject: "second", in: history.commits)
        firstCommitHash.set(firstCommit.hash)

        history.selectCommit(firstCommit)
        for await _ in firstCommitStarted.stream {
            break
        }
        XCTAssertTrue(history.isLoadingChangedFiles)

        history.selectCommit(secondCommit)
        await history.waitForPendingTasks()
        releaseFirstCommit.continuation.yield()
        releaseFirstCommit.continuation.finish()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(history.isLoadingChangedFiles)
        XCTAssertEqual(history.selectedCommit, secondCommit)
        XCTAssertEqual(history.changedFiles.map(\.path), ["second.txt"])
    }

    func testRetryActionsRecoverFromTimeoutAndPreserveRetainedDiff() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("a\n".utf8).write(to: repository.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: repository.appendingPathComponent("b.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        let shouldTimeoutPatch = LockedBox(false)
        let reader = GitRepositoryReader(boundedExecutor: { arguments, maxBytes, timeout in
            if arguments.contains("-p"), arguments.last == "b.txt", shouldTimeoutPatch.value {
                return GitProcessResult(stdout: Data(), exitCode: 15, isTruncated: false, timedOut: true)
            }
            return try await GitRepositoryReader.run(arguments, maxBytes: maxBytes, timeout: timeout)
        })

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository, reader: reader))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try XCTUnwrap(history.commits.first))
        await history.waitForPendingTasks()

        let fileA = try XCTUnwrap(history.changedFiles.first { $0.path == "a.txt" })
        let fileB = try XCTUnwrap(history.changedFiles.first { $0.path == "b.txt" })

        history.selectFile(fileA)
        await history.waitForPendingTasks()
        guard case .content(let retainedText) = history.patchResult else {
            return XCTFail("a.txt 应加载成功")
        }

        shouldTimeoutPatch.set(true)
        history.selectFile(fileB)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .failure(.timedOut, retainedContent: retainedText))
        XCTAssertFalse(history.isLoadingPatch)

        shouldTimeoutPatch.set(false)
        history.retryPatch()
        await history.waitForPendingTasks()
        guard case .content(let recoveredText) = history.patchResult else {
            return XCTFail("重试后 b.txt 应加载成功")
        }
        XCTAssertTrue(recoveredText.contains("b.txt"))
    }

    private func commit(subject: String, in commits: [GitCommit]) throws -> GitCommit {
        try XCTUnwrap(commits.first { $0.subject == subject })
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ value: Value) {
            self.storage = value
        }

        var value: Value {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func set(_ newValue: Value) {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }

        func withValue<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }
    }
}
