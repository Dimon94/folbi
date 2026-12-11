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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 2))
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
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
        guard case .content(let text, _) = history.patchResult else {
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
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
        guard case .content(let retainedText, _) = history.patchResult else {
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()

        history.selectCommit(try commit(subject: "exact", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "b.txt" }))
        await history.waitForPendingTasks()
        guard case .content(let exactText, _) = history.patchResult else {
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "text", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "text.txt" }))
        await history.waitForPendingTasks()

        guard case .content(let patchText, _) = history.patchResult else {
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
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

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "nine-hundred-kib", in: history.commits))
        await history.waitForPendingTasks()
        let file = try XCTUnwrap(history.changedFiles.first { $0.path == "nine-hundred-kib.txt" })

        history.selectFile(file)
        await history.waitForPendingTasks()
        guard case .content(let text, _) = history.patchResult else {
            return XCTFail("900 KiB 文本文件应返回正常 patch")
        }
        XCTAssertFalse(text.isEmpty)
    }

    func testActorExecutionRunsOffMainActorAndDiscardsStaleFileSelection() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("first\n".utf8).write(to: repository.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: repository.appendingPathComponent("second.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        let gate = AsyncPatchGate()

        let reader = GitRepositoryReader(beforeOperation: { tag in
            gate.recordOffMainThread(!Thread.isMainThread)
            if tag == "patch:first.txt" {
                try await gate.pauseFirstPatch()
            }
        })

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, reader: reader))
        history.enterHistory()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingCommits)

        history.selectCommit(try XCTUnwrap(history.commits.first))
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingChangedFiles)

        let firstFile = try XCTUnwrap(history.changedFiles.first { $0.path == "first.txt" })
        let secondFile = try XCTUnwrap(history.changedFiles.first { $0.path == "second.txt" })

        history.selectFile(firstFile)
        await gate.waitUntilFirstPatchStarted()
        XCTAssertTrue(history.isLoadingPatch)

        history.selectFile(secondFile)
        gate.releaseFirstPatch()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingPatch)

        XCTAssertEqual(history.selectedFile, secondFile)
        guard case .content(let text, _) = history.patchResult else {
            return XCTFail("第二次选择的文件应返回正常 patch")
        }
        XCTAssertTrue(text.contains("second.txt"))
        XCTAssertFalse(text.contains("first.txt"))

        let offMainFlags = gate.offMainThreadFlags()
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testUnbornHeadRepositoryLoadsEmptyHistoryWithoutError() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
        history.enterHistory()
        await history.waitForPendingTasks()

        XCTAssertEqual(history.commits, [])
        XCTAssertNil(history.commitsError)
        XCTAssertFalse(history.hasMoreCommits)
        XCTAssertFalse(history.isLoadingCommits)
    }

    func testWorkspaceRefreshGitHistoryRunsOffMainActorAndDiscardsStaleRootSwitch() async throws {
        let repoA = try GitTestSupport.makeRepository()
        let repoB = try GitTestSupport.makeRepository()
        defer {
            try? FileManager.default.removeItem(at: repoA)
            try? FileManager.default.removeItem(at: repoB)
        }

        let gate = AsyncPatchGate()
        let repoAPath = repoA.resolvingSymlinksInPath().path

        let reader = GitRepositoryReader(beforeOperation: { tag in
            if tag.hasPrefix("discover:") {
                gate.recordOffMainThread(!Thread.isMainThread)
                if tag.contains(repoAPath) {
                    try await gate.pauseFirstPatch()
                }
            }
        })

        let suiteName = "GitHistoryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(
            recentFoldersStore: RecentFoldersStore(userDefaults: defaults),
            gitRepositoryReader: reader
        )

        XCTAssertTrue(model.addRootFolder(repoA, presentsError: false))
        await gate.waitUntilFirstPatchStarted()

        XCTAssertTrue(model.addRootFolder(repoB, presentsError: false))
        gate.releaseFirstPatch()
        await model.waitForGitHistoryRefresh()

        XCTAssertEqual(
            model.gitHistory?.repositoryURL.resolvingSymlinksInPath(),
            repoB.resolvingSymlinksInPath()
        )
        XCTAssertEqual(model.treeSelectionURL, repoB.resolvingSymlinksInPath())

        let offMainFlags = gate.offMainThreadFlags()
        XCTAssertFalse(offMainFlags.isEmpty)
        XCTAssertTrue(offMainFlags.allSatisfy { $0 })
    }

    func testLoadingStatesToggleDuringAsyncHistoryReadsAndClearOnCompletion() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)

        let commitsGate = AsyncPatchGate()
        let filesGate = AsyncPatchGate()
        let patchGate = AsyncPatchGate()
        let counter = AsyncInvocationCounter()

        let reader = GitRepositoryReader(beforeOperation: { tag in
            if tag == "commits" {
                counter.increment()
                try await commitsGate.pauseFirstPatch()
            } else if tag == "changedFiles" {
                try await filesGate.pauseFirstPatch()
            } else if tag.hasPrefix("patch") {
                try await patchGate.pauseFirstPatch()
            }
        })

        let history = try XCTUnwrap(GitHistoryModel(repositoryURL: repository, pageSize: 1, reader: reader))
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertFalse(history.isLoadingChangedFiles)
        XCTAssertFalse(history.isLoadingPatch)

        history.enterHistory()
        XCTAssertTrue(history.isLoadingCommits)
        history.loadNextPage()
        await commitsGate.waitUntilFirstPatchStarted()
        commitsGate.releaseFirstPatch()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingCommits)
        XCTAssertEqual(history.commits.count, 1)
        XCTAssertEqual(counter.value, 1)

        let commit = try XCTUnwrap(history.commits.first)
        history.selectCommit(commit)
        XCTAssertTrue(history.isLoadingChangedFiles)
        await filesGate.waitUntilFirstPatchStarted()
        filesGate.releaseFirstPatch()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingChangedFiles)
        let file = try XCTUnwrap(history.changedFiles.first)

        history.selectFile(file)
        XCTAssertTrue(history.isLoadingPatch)
        await patchGate.waitUntilFirstPatchStarted()
        patchGate.releaseFirstPatch()
        await history.waitForPendingTasks()
        XCTAssertFalse(history.isLoadingPatch)
        if case .content = history.patchResult {
        } else {
            XCTFail("加载完成后应返回正常 patch")
        }
    }

    func testRetryActionsRecoverFromTimeoutAndPreserveRetainedDiff() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try Data("a\n".utf8).write(to: repository.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: repository.appendingPathComponent("b.txt"))
        try GitTestSupport.commitAll(subject: "root", in: repository)

        let toggle = AsyncTimeoutToggle()
        let reader = GitRepositoryReader(beforeOperation: { tag in
            if tag == "patch:b.txt", toggle.isEnabled {
                throw GitError.timedOut
            }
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
        guard case .content(let retainedText, _) = history.patchResult else {
            return XCTFail("a.txt 应加载成功")
        }

        toggle.setEnabled(true)
        history.selectFile(fileB)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.patchResult, .failure(.timedOut, retainedContent: retainedText))
        XCTAssertFalse(history.isLoadingPatch)

        toggle.setEnabled(false)
        history.retryPatch()
        await history.waitForPendingTasks()
        guard case .content(let recoveredText, _) = history.patchResult else {
            return XCTFail("重试后 b.txt 应加载成功")
        }
        XCTAssertTrue(recoveredText.contains("b.txt"))
    }

    func testSelectFileLoadsScopedRenamePatchForPureAndEditedRenames() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        try Data("pure\n".utf8).write(to: repository.appendingPathComponent("pure-old.txt"))
        let baseConfig = [
            "line1",
            "line2",
            "line3",
            "line4",
            "",
        ].joined(separator: "\n")
        try Data(baseConfig.utf8).write(to: repository.appendingPathComponent("edited-old.txt"))
        try GitTestSupport.commitAll(subject: "base", in: repository)

        try GitTestSupport.runGit(["mv", "pure-old.txt", "pure-new.txt"], in: repository)
        try GitTestSupport.runGit(["mv", "edited-old.txt", "edited-new.txt"], in: repository)
        let editedConfig = [
            "line1",
            "line2",
            "line3-updated",
            "line4",
            "",
        ].joined(separator: "\n")
        try Data(editedConfig.utf8).write(to: repository.appendingPathComponent("edited-new.txt"))
        try GitTestSupport.commitAll(subject: "rename", in: repository)

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "rename", in: history.commits))
        await history.waitForPendingTasks()

        let editedFile = try XCTUnwrap(history.changedFiles.first { $0.path == "edited-new.txt" })
        XCTAssertEqual(editedFile.status, .renamed)
        XCTAssertEqual(editedFile.previousPath, "edited-old.txt")

        history.selectFile(editedFile)
        await history.waitForPendingTasks()
        guard case .content(let editedText, let editedLossy) = history.patchResult else {
            return XCTFail("编辑后的重命名文件应返回正常 patch")
        }
        XCTAssertFalse(editedLossy)
        XCTAssertTrue(editedText.contains("rename from edited-old.txt"))
        XCTAssertTrue(editedText.contains("rename to edited-new.txt"))
        XCTAssertTrue(editedText.contains("-line3"))
        XCTAssertTrue(editedText.contains("+line3-updated"))
        XCTAssertFalse(editedText.contains("+line1"))

        let pureFile = try XCTUnwrap(history.changedFiles.first { $0.path == "pure-new.txt" })
        XCTAssertEqual(pureFile.status, .renamed)
        XCTAssertEqual(pureFile.previousPath, "pure-old.txt")

        history.selectFile(pureFile)
        await history.waitForPendingTasks()
        guard case .content(let pureText, let pureLossy) = history.patchResult else {
            return XCTFail("纯重命名文件应返回内容结果以展示无文本差异占位")
        }
        XCTAssertFalse(pureLossy)
        XCTAssertTrue(pureText.contains("rename from pure-old.txt"))
        XCTAssertTrue(InlineDiffParser.rows(from: pureText).isEmpty)
    }

    func testSelectCommitDistinguishesEmptyNonMergeCommitFromMergeCommit() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        try GitTestSupport.commitText("base\n", path: "base.txt", subject: "base", in: repository)
        try GitTestSupport.runGit(["commit", "--allow-empty", "-q", "-m", "empty"], in: repository)

        let mainBranch = try GitTestSupport.gitOutput(["branch", "--show-current"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try GitTestSupport.runGit(["switch", "-q", "-c", "side"], in: repository)
        try GitTestSupport.commitText("side\n", path: "side.txt", subject: "side", in: repository)
        try GitTestSupport.runGit(["switch", "-q", mainBranch], in: repository)
        try GitTestSupport.commitText("main\n", path: "main.txt", subject: "main", in: repository)
        try GitTestSupport.runGit(["merge", "-q", "--no-ff", "side", "-m", "merge"], in: repository)

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository, pageSize: 10))
        history.enterHistory()
        await history.waitForPendingTasks()

        let emptyCommit = try commit(subject: "empty", in: history.commits)
        XCTAssertEqual(emptyCommit.parentCount, 1)
        XCTAssertFalse(emptyCommit.isMergeCommit)
        history.selectCommit(emptyCommit)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.changedFiles, [])
        XCTAssertEqual(history.patchResult, .emptyCommit)

        let mergeCommit = try commit(subject: "merge", in: history.commits)
        XCTAssertEqual(mergeCommit.parentCount, 2)
        XCTAssertTrue(mergeCommit.isMergeCommit)
        history.selectCommit(mergeCommit)
        await history.waitForPendingTasks()
        XCTAssertEqual(history.changedFiles, [])
        XCTAssertEqual(history.patchResult, .mergeCommit)
    }

    func testSelectFileDecodesSmallNonUTF8PatchWithLossyFlag() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        var payload = Data("encoding=gbk\n".utf8)
        payload.append(contentsOf: [0xC4, 0xE3, 0xBA, 0xC3, 0x0A])
        try payload.write(to: repository.appendingPathComponent("gbk.txt"))
        try GitTestSupport.commitAll(subject: "gbk", in: repository)

        let history = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
        history.enterHistory()
        await history.waitForPendingTasks()
        history.selectCommit(try commit(subject: "gbk", in: history.commits))
        await history.waitForPendingTasks()
        history.selectFile(try XCTUnwrap(history.changedFiles.first { $0.path == "gbk.txt" }))
        await history.waitForPendingTasks()

        guard case .content(let text, let isLossyDecoded) = history.patchResult else {
            return XCTFail("小于 1 MiB 的非 UTF-8 文本文件应按容错模式返回内容")
        }
        XCTAssertTrue(isLossyDecoded)
        XCTAssertTrue(text.contains("+encoding=gbk"))
        XCTAssertTrue(text.contains("\u{FFFD}"))
    }

    private func commit(subject: String, in commits: [GitCommit]) throws -> GitCommit {
        try XCTUnwrap(commits.first { $0.subject == subject })
    }
}

private final class AsyncPatchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []
    private var started = false
    private var released = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func recordOffMainThread(_ isOffMain: Bool) {
        lock.lock()
        flags.append(isOffMain)
        lock.unlock()
    }

    func offMainThreadFlags() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return flags
    }

    func waitUntilFirstPatchStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if started {
                lock.unlock()
                continuation.resume()
            } else {
                startedContinuation = continuation
                lock.unlock()
            }
        }
    }

    func pauseFirstPatch() async throws {
        let toResumeStarted: CheckedContinuation<Void, Never>?
        lock.lock()
        started = true
        toResumeStarted = startedContinuation
        startedContinuation = nil
        lock.unlock()
        toResumeStarted?.resume()

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if released {
                    lock.unlock()
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            releaseFirstPatch()
        }
        try Task.checkCancellation()
    }

    func releaseFirstPatch() {
        let toResume: CheckedContinuation<Void, Never>?
        lock.lock()
        released = true
        toResume = releaseContinuation
        releaseContinuation = nil
        lock.unlock()
        toResume?.resume()
    }
}

private final class AsyncInvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class AsyncTimeoutToggle: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func setEnabled(_ newValue: Bool) {
        lock.lock()
        enabled = newValue
        lock.unlock()
    }
}
