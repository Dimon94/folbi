import XCTest
@testable import Folbi

final class GitRepositoryReaderTests: XCTestCase {
    func testReaderDiscoversRepositoryAndReadsPagedHistoryFilesAndPatch() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let child = repository.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)

        let reader = GitRepositoryReader()
        let topLevel = await reader.repositoryTopLevel(of: child)
        XCTAssertEqual(topLevel, repository.standardizedFileURL)

        let newest = try await reader.commits(in: repository, skip: 0, maxCount: 1)
        let oldest = try await reader.commits(in: repository, skip: 1, maxCount: 1)
        XCTAssertEqual(newest.map(\.subject), ["second"])
        XCTAssertEqual(oldest.map(\.subject), ["root"])

        let oldestFiles = try await reader.changedFiles(of: oldest[0].hash, in: repository)
        XCTAssertEqual(
            oldestFiles,
            [
                GitFileChange(status: .added, path: "note.txt"),
                GitFileChange(status: .added, path: "old.txt"),
            ]
        )
        let newestFiles = try await reader.changedFiles(of: newest[0].hash, in: repository)
        XCTAssertEqual(
            newestFiles,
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

    func testInjectedExecutorCoversFailClosedAndUnavailablePaths() async throws {
        let capturedArguments = LockedBox<[String]>([])
        let nonRepository = GitRepositoryReader { arguments in
            capturedArguments.set(arguments)
            return GitProcessResult(stdout: Data(), exitCode: 128)
        }
        let directory = URL(fileURLWithPath: "/tmp/not-a-repository")

        let discovered = await nonRepository.repositoryTopLevel(of: directory)
        XCTAssertNil(discovered)
        XCTAssertEqual(capturedArguments.value, [
            "-c", "log.showSignature=false",
            "-c", "gpg.program=false",
            "-c", "core.sshCommand=false",
            "-c", "protocol.ext.allow=never",
            "-c", "core.fsmonitor=false",
            "-c", "diff.external=",
            "-c", "core.pager=cat",
            "-c", "core.hooksPath=/dev/null",
            "-C", directory.path, "rev-parse", "--show-toplevel",
        ])
        await assertThrowsGitError(.notRepository) {
            try await nonRepository.commits(in: directory, skip: 0, maxCount: 100)
        }

        let unavailable = GitRepositoryReader { _ in throw StubError.unavailable }
        let unavailableTopLevel = await unavailable.repositoryTopLevel(of: directory)
        XCTAssertNil(unavailableTopLevel)
        await assertThrowsGitError(.gitUnavailable) {
            try await unavailable.commits(in: directory, skip: 0, maxCount: 100)
        }
    }

    func testReaderIsolatesUntrustedGitConfigAndDisablesLazyFetch() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let canaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: canaryDirectory, withIntermediateDirectories: false)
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
        let didExecute = LockedBox(false)
        let reader = GitRepositoryReader { _ in
            didExecute.set(true)
            return GitProcessResult(stdout: Data(), exitCode: 0)
        }

        await assertThrowsGitError(.parseFailed) {
            try await reader.changedFiles(of: "--help", in: URL(fileURLWithPath: "/tmp/repository"))
        }
        XCTAssertFalse(didExecute.value)
    }

    func testReaderTerminatesEarlyAndCapsBufferedBytesForOversizePatch() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }

        let hugePayload = Data(repeating: 0x61, count: 10 * 1_024 * 1_024)
        try hugePayload.write(to: repository.appendingPathComponent("huge.txt"))
        try runGit(["add", "huge.txt"], in: repository)
        try runGit(["commit", "-q", "-m", "huge"], in: repository, date: "2026-08-24T12:00:00+08:00")
        let hugeHash = try runGitOutput(["rev-parse", "HEAD"], in: repository)

        let rawResult = try await GitRepositoryReader.run(
            [
                "--literal-pathspecs",
                "-C", repository.path,
                "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "--no-commit-id", "--root", "-p", hugeHash,
                "--", "huge.txt",
            ],
            maxBytes: GitRepositoryReader.maximumPatchBytes
        )
        XCTAssertTrue(rawResult.isTruncated)
        XCTAssertFalse(rawResult.timedOut)
        XCTAssertEqual(rawResult.stdout.count, GitRepositoryReader.maximumPatchBytes + 1)

        let reader = GitRepositoryReader()
        await assertThrowsGitError(.exceedsLimit) {
            try await reader.patch(of: hugeHash, path: "huge.txt", in: repository)
        }
    }

    func testReaderHandlesSubprocessTimeoutCleanly() async throws {
        let result = try await GitRepositoryReader.run(
            ["5"],
            maxBytes: 1_024,
            timeout: 0.1,
            executableURL: URL(fileURLWithPath: "/bin/sleep")
        )
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.isTruncated)

        let reader = GitRepositoryReader(timeout: 0.1) { _, _, _ in
            GitProcessResult(stdout: Data(), exitCode: 15, isTruncated: false, timedOut: true)
        }
        let directory = URL(fileURLWithPath: "/tmp/repository")
        await assertThrowsGitError(.timedOut) {
            try await reader.commits(in: directory, skip: 0, maxCount: 10)
        }
    }

    func testReaderCancelsStalledSubprocessOnTaskCancellation() async {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task {
            try await GitRepositoryReader.run(
                ["5"],
                maxBytes: 1_024,
                timeout: 10,
                executableURL: URL(fileURLWithPath: "/bin/sleep")
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后的子进程应抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(clock.now - start, .seconds(2))
        } catch {
            XCTFail("取消后的子进程不应抛出非取消错误：\(error)")
        }
    }

    func testReaderReturnsEmptyCommitsForNewlyInitializedRepository() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: repository) }
        try runGit(["init", "-q"], in: repository)

        let reader = GitRepositoryReader()
        let topLevel = await reader.repositoryTopLevel(of: repository)
        XCTAssertEqual(topLevel, repository.standardizedFileURL)
        let commits = try await reader.commits(in: repository, skip: 0, maxCount: 50)
        XCTAssertEqual(commits, [])
    }

    private func assertThrowsGitError<T>(
        _ expected: GitError,
        _ operation: () async throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await operation()
            XCTFail("应抛出 \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GitError, expected, file: file, line: line)
        }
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
    }

    private func makeRepository() throws -> URL {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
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
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) 应成功")
        return try XCTUnwrap(String(data: data, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum StubError: Error {
        case unavailable
    }
}
