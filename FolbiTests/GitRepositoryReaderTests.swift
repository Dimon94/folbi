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

        let nonRepository = try GitTestSupport.makeTemporaryDirectory()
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
        let nonRepository = try GitTestSupport.makeTemporaryDirectory()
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

    private func runGitOutput(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) 应成功")
        return try XCTUnwrap(String(data: data, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
