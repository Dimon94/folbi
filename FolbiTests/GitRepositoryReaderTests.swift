import Darwin
import XCTest
@testable import Folbi

final class GitRepositoryReaderTests: XCTestCase {
    func testReaderDiscoversRepositoryAndReadsPagedHistoryFilesAndPatch() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let child = repository.appendingPathComponent("Sources/Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)

        let reader = GitRepositoryReader()
        let discovered = await reader.repositoryTopLevel(of: child)
        XCTAssertEqual(discovered, repository.standardizedFileURL)

        let nonRepository = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: nonRepository) }
        let nonRepoResult = await reader.repositoryTopLevel(of: nonRepository)
        XCTAssertNil(nonRepoResult)

        let newest = try await reader.commits(in: repository, skip: 0, maxCount: 1)
        let oldest = try await reader.commits(in: repository, skip: 1, maxCount: 1)
        let pastEnd = try await reader.commits(in: repository, skip: 2, maxCount: 1)
        XCTAssertEqual(newest.map(\.subject), ["second"])
        XCTAssertEqual(oldest.map(\.subject), ["root"])
        XCTAssertEqual(pastEnd, [])
        XCTAssertEqual(newest.first?.authorName, "Folbi Tests")
        XCTAssertEqual(newest.first?.authorEmail, "folbi@example.com")

        let rootChanges = try await reader.changedFiles(of: oldest[0].hash, in: repository)
        XCTAssertEqual(
            rootChanges,
            [
                GitFileChange(status: .added, path: "note.txt"),
                GitFileChange(status: .added, path: "old.txt"),
            ]
        )

        let secondChanges = try await reader.changedFiles(of: newest[0].hash, in: repository)
        XCTAssertEqual(
            secondChanges,
            [
                GitFileChange(status: .added, path: ":literal.txt"),
                GitFileChange(status: .modified, path: "note.txt"),
                GitFileChange(status: .renamed, path: "renamed.txt", previousPath: "old.txt"),
                GitFileChange(status: .added, path: "second.txt"),
            ]
        )

        let patch = try await reader.patch(of: newest[0].hash, path: "note.txt", in: repository)
        XCTAssertTrue(patch.text.contains("-one"))
        XCTAssertTrue(patch.text.contains("+two"))
        let literalPatch = try await reader.patch(of: newest[0].hash, path: ":literal.txt", in: repository)
        XCTAssertTrue(literalPatch.text.contains("+literal"))
    }

    func testReaderHandlesUnbornHeadWithoutError() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let reader = GitRepositoryReader()
        let discovered = await reader.repositoryTopLevel(of: repository)
        XCTAssertEqual(discovered, repository.standardizedFileURL)

        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 50)
        XCTAssertEqual(commits, [])
    }

    func testReaderHandlesUnicodeAndUnusualPaths() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let dir = repository.appendingPathComponent("目录", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let unusualName = "空 格\n文件.md"
        let unusualURL = dir.appendingPathComponent(unusualName)
        try Data("中文内容\n".utf8).write(to: unusualURL)
        try GitTestSupport.commitAll(subject: "unicode", in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 1)
        let hash = try XCTUnwrap(commits.first?.hash)

        let changes = try await reader.changedFiles(of: hash, in: repository)
        XCTAssertEqual(changes, [GitFileChange(status: .added, path: "目录/\(unusualName)")])

        let patch = try await reader.patch(of: hash, path: "目录/\(unusualName)", in: repository)
        XCTAssertTrue(patch.text.contains("+中文内容"))
    }

    func testReaderHandlesBinaryFilesAndMergeCommits() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        try GitTestSupport.commitText("base\n", path: "base.txt", subject: "base", in: repository)
        try Data([0, 1, 2, 3, 0, 255]).write(to: repository.appendingPathComponent("bin.dat"))
        try GitTestSupport.commitAll(subject: "binary", in: repository)

        let mainBranch = try GitTestSupport.gitOutput(["branch", "--show-current"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try GitTestSupport.runGit(["switch", "-q", "-c", "side"], in: repository)
        try GitTestSupport.commitText("side\n", path: "side.txt", subject: "side", in: repository)
        try GitTestSupport.runGit(["switch", "-q", mainBranch], in: repository)
        try GitTestSupport.commitText("main\n", path: "main.txt", subject: "main", in: repository)
        try GitTestSupport.runGit(["merge", "-q", "--no-ff", "side", "-m", "merge"], in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 10)
        let binaryCommit = try XCTUnwrap(commits.first { $0.subject == "binary" })
        let mergeCommit = try XCTUnwrap(commits.first { $0.subject == "merge" })

        let binaryPatch = try await reader.patch(of: binaryCommit.hash, path: "bin.dat", in: repository)
        XCTAssertTrue(binaryPatch.text.contains("Binary files "))

        let mergeFiles = try await reader.changedFiles(of: mergeCommit.hash, in: repository)
        XCTAssertEqual(mergeFiles, [])
        let mergePatch = try await reader.patch(of: mergeCommit.hash, path: nil, in: repository)
        XCTAssertEqual(mergePatch, GitPatch(text: ""))
    }

    func testReaderRejectsInvalidArgumentsAndMissingRepository() async throws {
        let nonRepository = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: nonRepository) }
        let reader = GitRepositoryReader()

        do {
            _ = try await reader.commits(in: nonRepository, skip: 0, maxCount: 10)
            XCTFail("Expected GitError.notRepository")
        } catch {
            XCTAssertEqual(error as? GitError, .notRepository)
        }

        do {
            _ = try await reader.changedFiles(of: "--help", in: nonRepository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }

        do {
            _ = try await reader.commits(in: nonRepository, skip: -1, maxCount: 10)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
    }

    func testReaderIsolatesUntrustedGitConfigAndDisablesLazyFetch() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let canaryDirectory = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: canaryDirectory) }

        let markerURL = canaryDirectory.appendingPathComponent("triggered")
        let canaryScript = canaryDirectory.appendingPathComponent("canary.sh")
        let scriptContent = "#!/bin/sh\necho triggered > \"\(markerURL.path)\"\nexit 1\n"
        try Data(scriptContent.utf8).write(to: canaryScript)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: canaryScript.path
        )

        let treeHash = try runGitOutput(["rev-parse", "HEAD^{tree}"], in: repository)
        let parentHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)
        let signedCommitObject = [
            "tree \(treeHash)",
            "parent \(parentHash)",
            "author Folbi Tests <folbi@example.com> 1700000000 +0000",
            "committer Folbi Tests <folbi@example.com> 1700000000 +0000",
            "gpgsig -----BEGIN PGP SIGNATURE-----",
            " ",
            " dummy",
            " -----END PGP SIGNATURE-----",
            "",
            "signed",
            "",
        ].joined(separator: "\n")
        let signedHash = try runGitOutput(
            ["hash-object", "-t", "commit", "-w", "--stdin"],
            in: repository,
            stdin: Data(signedCommitObject.utf8)
        )
        try runGit(["update-ref", "HEAD", signedHash], in: repository)

        try runGit(["config", "log.showSignature", "true"], in: repository)
        try runGit(["config", "gpg.program", canaryScript.path], in: repository)
        try runGit(["config", "diff.external", canaryScript.path], in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 10)
        XCTAssertEqual(commits.first?.hash, signedHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        let patch = try await reader.patch(of: parentHash, path: "note.txt", in: repository)
        XCTAssertTrue(patch.text.contains("+two"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        let blobHash = try runGitOutput(["rev-parse", "\(parentHash):note.txt"], in: repository)
        let blobObject = repository
            .appendingPathComponent(".git/objects", isDirectory: true)
            .appendingPathComponent(String(blobHash.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(blobHash.dropFirst(2)))
        try FileManager.default.removeItem(at: blobObject)
        try FileManager.default.removeItem(at: repository.appendingPathComponent("note.txt"))

        try runGit(["config", "core.repositoryFormatVersion", "1"], in: repository)
        try runGit(["config", "extensions.partialclone", "origin"], in: repository)
        try runGit(["config", "remote.origin.url", "ssh://example.invalid/repo.git"], in: repository)
        try runGit(["config", "remote.origin.promisor", "true"], in: repository)
        try runGit(["config", "core.sshCommand", canaryScript.path], in: repository)

        _ = try? await reader.patch(of: parentHash, path: "note.txt", in: repository)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testReaderRejectsInvalidHashBeforeExecution() async {
        let tracker = OperationExecutionTracker()
        let reader = GitRepositoryReader(beforeOperation: { _ in
            tracker.markExecuted()
        })
        let repository = URL(fileURLWithPath: "/tmp/repository")

        do {
            _ = try await reader.changedFiles(of: "--help", in: repository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        do {
            _ = try await reader.patch(of: "--help", path: "note.txt", in: repository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        do {
            _ = try await reader.patch(of: "", path: nil, in: repository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        XCTAssertFalse(tracker.didExecute)
    }

    func testPatchRejectsNegativeMaxBytesBeforeExecution() async {
        let tracker = OperationExecutionTracker()
        let reader = GitRepositoryReader(beforeOperation: { _ in
            tracker.markExecuted()
        })

        do {
            _ = try await reader.patch(
                of: String(repeating: "a", count: 40),
                path: "note.txt",
                in: URL(fileURLWithPath: "/tmp/repository"),
                maxBytes: -1
            )
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        XCTAssertFalse(tracker.didExecute)
    }

    func testPatchRespectsExactOneMiBBoundary() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let limit = 1_048_576
        let reader = GitRepositoryReader()

        var probeData = Data(repeating: 0x61, count: 1_048_000)
        probeData.append(0x0A)
        try probeData.write(to: repository.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "probe"], in: repository)
        let probeHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)
        let probePatch = try await reader.patch(of: probeHash, path: "a.txt", in: repository)
        let overhead = probePatch.text.utf8.count - probeData.count

        var exactData = Data(repeating: 0x61, count: limit - overhead - 1)
        exactData.append(0x0A)
        try exactData.write(to: repository.appendingPathComponent("b.txt"))
        try runGit(["add", "b.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "exact"], in: repository)
        let exactHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)

        let boundedExact = try await reader.patch(of: exactHash, path: "b.txt", in: repository, maxBytes: limit)
        XCTAssertEqual(boundedExact.text.utf8.count, limit)

        do {
            _ = try await reader.patch(of: exactHash, path: "b.txt", in: repository, maxBytes: limit - 1)
            XCTFail("Expected GitError.exceedsLimit")
        } catch {
            XCTAssertEqual(error as? GitError, .exceedsLimit)
        }

        var overData = Data(repeating: 0x61, count: limit + 1 - overhead - 1)
        overData.append(0x0A)
        try overData.write(to: repository.appendingPathComponent("c.txt"))
        try runGit(["add", "c.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "over"], in: repository)
        let overHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)

        let allowedOver = try await reader.patch(of: overHash, path: "c.txt", in: repository, maxBytes: limit + 1)
        XCTAssertEqual(allowedOver.text.utf8.count, limit + 1)

        do {
            _ = try await reader.patch(of: overHash, path: "c.txt", in: repository, maxBytes: limit)
            XCTFail("Expected GitError.exceedsLimit")
        } catch {
            XCTAssertEqual(error as? GitError, .exceedsLimit)
        }
    }

    func testReaderAbortsInsideCallbackWhenPatchExceedsLimit() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let hugePayload = Data(repeating: 0x61, count: 2 * 1_024 * 1_024)
        try hugePayload.write(to: repository.appendingPathComponent("huge.txt"))
        try runGit(["add", "huge.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "huge"], in: repository, date: "2026-08-24T12:00:00+08:00")
        let hugeHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)

        let reader = GitRepositoryReader()
        do {
            _ = try await reader.patch(of: hugeHash, path: "huge.txt", in: repository)
            XCTFail("Expected GitError.exceedsLimit")
        } catch {
            XCTAssertEqual(error as? GitError, .exceedsLimit)
        }
    }

    func testReaderHonorsCooperativeTaskCancellation() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let reader = GitRepositoryReader()
        let task = Task {
            try await reader.commits(in: repository, skip: 0, maxCount: 10)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testReaderProducesScopedRenamePatchesForPureAndEditedRenames() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        try Data("pure line\n".utf8).write(to: repository.appendingPathComponent("pure-old.txt"))
        let originalConfig = [
            "# Folbi Configuration",
            "encoding = \"auto\"",
            "mode = \"strict\"",
            "read_only = true",
            "",
        ].joined(separator: "\n")
        try Data(originalConfig.utf8).write(to: repository.appendingPathComponent("config-old.txt"))
        try GitTestSupport.commitAll(subject: "base", in: repository)

        try runGit(["mv", "pure-old.txt", "pure-new.txt"], in: repository)
        try runGit(["mv", "config-old.txt", "config-new.txt"], in: repository)
        let updatedConfig = [
            "# Folbi Configuration",
            "encoding = \"auto\"",
            "mode = \"lenient\"",
            "read_only = true",
            "",
        ].joined(separator: "\n")
        try Data(updatedConfig.utf8).write(to: repository.appendingPathComponent("config-new.txt"))
        try Data("replacement\n".utf8).write(to: repository.appendingPathComponent("pure-old.txt"))
        try GitTestSupport.commitAll(subject: "renames", in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 2)
        let renameCommit = try XCTUnwrap(commits.first { $0.subject == "renames" })

        let editedPatch = try await reader.patch(
            of: renameCommit.hash,
            path: "config-new.txt",
            previousPath: "config-old.txt",
            in: repository
        )
        XCTAssertFalse(editedPatch.isLossyDecoded)
        XCTAssertTrue(editedPatch.text.contains("rename from config-old.txt"))
        XCTAssertTrue(editedPatch.text.contains("rename to config-new.txt"))
        XCTAssertTrue(editedPatch.text.contains("-mode = \"strict\""))
        XCTAssertTrue(editedPatch.text.contains("+mode = \"lenient\""))
        XCTAssertFalse(editedPatch.text.contains("+# Folbi Configuration"))

        let pureRepo = try makeRepository()
        defer { try? FileManager.default.removeItem(at: pureRepo) }
        let pureCommits = try await reader.commits(in: pureRepo, skip: 0, maxCount: 2)
        let pureRenameCommit = try XCTUnwrap(pureCommits.first { $0.subject == "second" })
        let purePatch = try await reader.patch(
            of: pureRenameCommit.hash,
            path: "renamed.txt",
            previousPath: "old.txt",
            in: pureRepo
        )
        XCTAssertTrue(purePatch.text.contains("rename from old.txt"))
        XCTAssertTrue(purePatch.text.contains("rename to renamed.txt"))
        XCTAssertFalse(purePatch.text.contains("+rename"))
        XCTAssertFalse(purePatch.text.contains("@@"))

        let unmatchedPatch = try await reader.patch(
            of: renameCommit.hash,
            path: "pure-new.txt",
            previousPath: "pure-old.txt",
            in: repository
        )
        XCTAssertFalse(unmatchedPatch.text.contains("+replacement"))
    }

    func testReaderRejectsInvalidPreviousPathBeforeExecution() async {
        let tracker = OperationExecutionTracker()
        let reader = GitRepositoryReader(beforeOperation: { _ in
            tracker.markExecuted()
        })
        let hash = String(repeating: "a", count: 40)
        let repository = URL(fileURLWithPath: "/tmp/repository")

        do {
            _ = try await reader.patch(of: hash, path: "new.txt", previousPath: "", in: repository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        do {
            _ = try await reader.patch(of: hash, path: nil, previousPath: "old.txt", in: repository)
            XCTFail("Expected GitError.parseFailed")
        } catch {
            XCTAssertEqual(error as? GitError, .parseFailed)
        }
        XCTAssertFalse(tracker.didExecute)
    }

    func testReaderRecordsParentCountForRootNormalEmptyAndMergeCommits() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        try GitTestSupport.commitText("root\n", path: "root.txt", subject: "root", in: repository)
        try runGit(["commit", "--allow-empty", "-q", "-m", "empty"], in: repository)

        let mainBranch = try GitTestSupport.gitOutput(["branch", "--show-current"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try GitTestSupport.runGit(["switch", "-q", "-c", "side"], in: repository)
        try GitTestSupport.commitText("side\n", path: "side.txt", subject: "side", in: repository)
        try GitTestSupport.runGit(["switch", "-q", mainBranch], in: repository)
        try GitTestSupport.commitText("main\n", path: "main.txt", subject: "main", in: repository)
        try GitTestSupport.runGit(["merge", "-q", "--no-ff", "side", "-m", "merge"], in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 10)
        let rootCommit = try XCTUnwrap(commits.first { $0.subject == "root" })
        let emptyCommit = try XCTUnwrap(commits.first { $0.subject == "empty" })
        let mainCommit = try XCTUnwrap(commits.first { $0.subject == "main" })
        let mergeCommit = try XCTUnwrap(commits.first { $0.subject == "merge" })

        XCTAssertEqual(rootCommit.parentCount, 0)
        XCTAssertFalse(rootCommit.isMergeCommit)
        XCTAssertEqual(emptyCommit.parentCount, 1)
        XCTAssertFalse(emptyCommit.isMergeCommit)
        XCTAssertEqual(mainCommit.parentCount, 1)
        XCTAssertFalse(mainCommit.isMergeCommit)
        XCTAssertEqual(mergeCommit.parentCount, 2)
        XCTAssertTrue(mergeCommit.isMergeCommit)

        let emptyFiles = try await reader.changedFiles(of: emptyCommit.hash, in: repository)
        XCTAssertEqual(emptyFiles, [])
    }

    func testReaderDecodesSmallNonUTF8PatchWithLossyFallback() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        var gbkData = Data("header=legacy\n".utf8)
        gbkData.append(contentsOf: [0xC4, 0xE3, 0xBA, 0xC3, 0x0A])
        try gbkData.write(to: repository.appendingPathComponent("legacy.txt"))
        try GitTestSupport.commitAll(subject: "legacy", in: repository)

        let reader = GitRepositoryReader()
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 1)
        let commit = try XCTUnwrap(commits.first)

        let patch = try await reader.patch(of: commit.hash, path: "legacy.txt", in: repository)
        XCTAssertTrue(patch.isLossyDecoded)
        XCTAssertGreaterThan(patch.rawByteCount, 0)
        XCTAssertLessThan(patch.rawByteCount, GitRepositoryReader.maximumPatchBytes)
        XCTAssertTrue(patch.text.contains("+header=legacy"))
        XCTAssertTrue(patch.text.contains("\u{FFFD}"))
    }

    private func makeRepository() throws -> URL {
        let repository = try TemporaryDirectoryTestSupport.makeTemporaryDirectory()
        try runGit(["init", "-q"], in: repository)
        try runGit(["config", "user.name", "Folbi Tests"], in: repository)
        try runGit(["config", "user.email", "folbi@example.com"], in: repository)

        try Data("one\n".utf8).write(to: repository.appendingPathComponent("note.txt"))
        try Data("rename\n".utf8).write(to: repository.appendingPathComponent("old.txt"))
        try runGit(["add", "note.txt", "old.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "root"], in: repository, date: "2026-08-24T10:00:00+08:00")

        try Data("two\n".utf8).write(to: repository.appendingPathComponent("note.txt"))
        try Data("second\n".utf8).write(to: repository.appendingPathComponent("second.txt"))
        try Data("literal\n".utf8).write(to: repository.appendingPathComponent(":literal.txt"))
        try runGit(["mv", "old.txt", "renamed.txt"], in: repository)
        try runGit(["add", "--all"], in: repository)
        try runGit(["commit", "-q", "-m", "second"], in: repository, date: "2026-08-24T11:00:00+08:00")
        return repository
    }

    private func runGit(_ arguments: [String], in directory: URL, date: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let date {
            process.environment = ProcessInfo.processInfo.environment.merging([
                "GIT_AUTHOR_DATE": date,
                "GIT_COMMITTER_DATE": date,
            ]) { _, fixed in fixed }
        }
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) 应成功")
    }

    private func runGitOutput(_ arguments: [String], in directory: URL, stdin: Data? = nil) throws -> String {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        if let stdin {
            let inputPipe = Pipe()
            process.standardInput = inputPipe
            try process.run()
            inputPipe.fileHandleForWriting.write(stdin)
            inputPipe.fileHandleForWriting.closeFile()
        } else {
            try process.run()
        }
        let data = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) 应成功")
        return try XCTUnwrap(String(data: data, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class OperationExecutionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var executed = false

    var didExecute: Bool {
        lock.lock()
        defer { lock.unlock() }
        return executed
    }

    func markExecuted() {
        lock.lock()
        executed = true
        lock.unlock()
    }
}
