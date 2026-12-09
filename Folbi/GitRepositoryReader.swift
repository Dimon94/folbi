import Foundation

// COORD: repo://Folbi/GitRepositoryReader.swift
// INPUT: /usr/bin/git 与 repo://docs/adr/0003-git-cli-over-binding-library.md 的只读命令合同。
// OUTPUT: 仓库顶层、提交、变更文件、patch 或稳定的 GitError。
// POS: Git CLI 跨进程门面；不拥有 Git 会话状态，不写 .git 或工作区。
// TEST: repo://FolbiTests/GitRepositoryReaderTests.swift

enum GitError: Error, Equatable, LocalizedError, Sendable {
    case gitUnavailable
    case notRepository
    case parseFailed
    case timedOut
    case exceedsLimit

    var errorDescription: String? {
        switch self {
        case .gitUnavailable:
            return "Git 不可用。"
        case .notRepository:
            return "文件夹不在 Git 仓库中。"
        case .parseFailed:
            return "无法读取 Git 历史。"
        case .timedOut:
            return "读取 Git 历史超时。"
        case .exceedsLimit:
            return "Git 输出超过大小上限。"
        }
    }
}

struct GitProcessResult: Sendable {
    let stdout: Data
    let exitCode: Int32
    let isTruncated: Bool
    let timedOut: Bool

    init(stdout: Data, exitCode: Int32, isTruncated: Bool = false, timedOut: Bool = false) {
        self.stdout = stdout
        self.exitCode = exitCode
        self.isTruncated = isTruncated
        self.timedOut = timedOut
    }
}

final class ProcessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        self.process = process
        return true
    }

    func detach() {
        lock.lock()
        defer { lock.unlock() }
        process = nil
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let process = self.process
        lock.unlock()

        if let process, process.isRunning {
            process.terminate()
        }
    }
}

private final class ProcessTimeoutState: @unchecked Sendable {
    private let lock = NSLock()
    private var timedOut = false

    var isTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func markTimedOut() {
        lock.lock()
        defer { lock.unlock() }
        timedOut = true
    }
}

/// git CLI 的只读门面。它只执行仓库识别、提交列表、变更文件和 patch 命令。
/// 测试坐标：repo://FolbiTests/GitRepositoryReaderTests.swift。
struct GitRepositoryReader: @unchecked Sendable {
    typealias Executor = ([String], Int, TimeInterval) throws -> GitProcessResult

    static let defaultTimeout: TimeInterval = 15
    static let maximumTopLevelBytes = 64 * 1_024
    static let maximumCommitsBytes = 4 * 1_024 * 1_024
    static let maximumChangedFilesBytes = 4 * 1_024 * 1_024
    static let maximumPatchBytes = 1_024 * 1_024

    private static let readChunkSize = 64 * 1_024

    private static let isolatedConfigArguments = [
        "-c", "log.showSignature=false",
        "-c", "gpg.program=false",
        "-c", "core.sshCommand=false",
        "-c", "protocol.ext.allow=never",
        "-c", "core.fsmonitor=false",
        "-c", "diff.external=",
        "-c", "core.pager=cat",
        "-c", "core.hooksPath=/dev/null",
    ]

    private static let isolatedEnvironmentOverrides = [
        "GIT_NO_LAZY_FETCH": "1",
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_OPTIONAL_LOCKS": "0",
    ]

    private let timeout: TimeInterval
    private let runExecutor: ([String], Int, TimeInterval, ProcessCancellation?) throws -> GitProcessResult

    init(timeout: TimeInterval = Self.defaultTimeout) {
        self.timeout = timeout
        self.runExecutor = { arguments, maxBytes, timeout, cancellation in
            try Self.run(
                arguments,
                maxBytes: maxBytes,
                timeout: timeout,
                cancellation: cancellation
            )
        }
    }

    init(timeout: TimeInterval = Self.defaultTimeout, boundedExecutor: @escaping Executor) {
        self.timeout = timeout
        self.runExecutor = { arguments, maxBytes, timeout, _ in
            try boundedExecutor(arguments, maxBytes, timeout)
        }
    }

    init(executor: @escaping ([String]) throws -> GitProcessResult) {
        self.timeout = Self.defaultTimeout
        self.runExecutor = { arguments, _, _, _ in
            try executor(arguments)
        }
    }

    /// 从目录向上识别仓库。执行或解析失败时 fail closed，返回 nil。
    func repositoryTopLevel(of directory: URL) -> URL? {
        repositoryTopLevel(of: directory, cancellation: nil)
    }

    func repositoryTopLevelAsync(of directory: URL) async -> URL? {
        (try? await Self.runOffMainActor { cancellation in
            self.repositoryTopLevel(of: directory, cancellation: cancellation)
        }) ?? nil
    }

    private func repositoryTopLevel(of directory: URL, cancellation: ProcessCancellation?) -> URL? {
        guard let result = try? execute([
            "-C", directory.path,
            "rev-parse", "--show-toplevel",
        ], maxBytes: Self.maximumTopLevelBytes, cancellation: cancellation),
              !result.isTruncated
        else {
            return nil
        }
        return try? GitOutputParser.repositoryTopLevel(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 分页读取提交。skip 必须非负，maxCount 必须为正数。
    func commits(in repository: URL, skip: Int, maxCount: Int) throws -> [GitCommit] {
        try commits(in: repository, skip: skip, maxCount: maxCount, cancellation: nil)
    }

    func commitsAsync(in repository: URL, skip: Int, maxCount: Int) async throws -> [GitCommit] {
        try await Self.runOffMainActor { cancellation in
            try self.commits(in: repository, skip: skip, maxCount: maxCount, cancellation: cancellation)
        }
    }

    /// 读取一个提交的变更文件。根提交按对空树的创建事件处理。
    /// PARAM: `-M` 启用 Git 默认重命名检测，输出由 parser 映射为 renamed 与 previousPath。
    func changedFiles(of hash: String, in repository: URL) throws -> [GitFileChange] {
        try changedFiles(of: hash, in: repository, cancellation: nil)
    }

    func changedFilesAsync(of hash: String, in repository: URL) async throws -> [GitFileChange] {
        try await Self.runOffMainActor { cancellation in
            try self.changedFiles(of: hash, in: repository, cancellation: cancellation)
        }
    }

    /// 读取一个提交或其中一个文件的 unified patch。
    func patch(
        of hash: String,
        path: String?,
        in repository: URL,
        maxBytes: Int = Self.maximumPatchBytes
    ) throws -> GitPatch {
        try patch(of: hash, path: path, in: repository, maxBytes: maxBytes, cancellation: nil)
    }

    func patchAsync(
        of hash: String,
        path: String?,
        in repository: URL,
        maxBytes: Int = Self.maximumPatchBytes
    ) async throws -> GitPatch {
        try await Self.runOffMainActor { cancellation in
            try self.patch(of: hash, path: path, in: repository, maxBytes: maxBytes, cancellation: cancellation)
        }
    }

    private func commits(
        in repository: URL,
        skip: Int,
        maxCount: Int,
        cancellation: ProcessCancellation?
    ) throws -> [GitCommit] {
        guard skip >= 0, maxCount > 0 else { throw GitError.parseFailed }
        let result = try execute([
            "-C", repository.path,
            "log",
            "--format=%H%x00%an%x00%ae%x00%aI%x00%s",
            "-z",
            "--max-count=\(maxCount)",
            "--skip=\(skip)",
        ], maxBytes: Self.maximumCommitsBytes, cancellation: cancellation)
        guard !result.isTruncated else { throw GitError.exceedsLimit }
        let hasUnbornHead: Bool
        if result.exitCode == 128, result.stdout.isEmpty {
            let head = try execute([
                "-C", repository.path,
                "rev-parse", "--verify", "--quiet", "HEAD",
            ], maxBytes: Self.maximumTopLevelBytes, cancellation: cancellation)
            hasUnbornHead = head.exitCode == 1 && !head.isTruncated
        } else {
            hasUnbornHead = false
        }
        return try GitOutputParser.commits(
            stdout: result.stdout,
            exitCode: result.exitCode,
            hasUnbornHead: hasUnbornHead
        )
    }

    private func changedFiles(
        of hash: String,
        in repository: URL,
        cancellation: ProcessCancellation?
    ) throws -> [GitFileChange] {
        try GitOutputParser.validateCommitHash(hash)
        let result = try execute([
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "-M", "--no-commit-id", "--root", "--name-status", "-z", hash,
        ], maxBytes: Self.maximumChangedFilesBytes, cancellation: cancellation)
        guard !result.isTruncated else { throw GitError.exceedsLimit }
        return try GitOutputParser.changedFiles(stdout: result.stdout, exitCode: result.exitCode)
    }

    private func patch(
        of hash: String,
        path: String?,
        in repository: URL,
        maxBytes: Int,
        cancellation: ProcessCancellation?
    ) throws -> GitPatch {
        try GitOutputParser.validateCommitHash(hash)
        guard maxBytes >= 0 else { throw GitError.parseFailed }
        var arguments = [
            "--literal-pathspecs",
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "--no-commit-id", "--root", "-p", hash,
        ]
        if let path {
            try validateArgument(path)
            arguments += ["--", path]
        }
        let result = try execute(arguments, maxBytes: maxBytes, cancellation: cancellation)
        return try GitOutputParser.patch(
            stdout: result.stdout,
            exitCode: result.exitCode,
            isTruncated: result.isTruncated,
            maximumBytes: maxBytes
        )
    }

    private func execute(
        _ arguments: [String],
        maxBytes: Int,
        cancellation: ProcessCancellation? = nil
    ) throws -> GitProcessResult {
        let result: GitProcessResult
        do {
            result = try runExecutor(Self.isolatedConfigArguments + arguments, maxBytes, timeout, cancellation)
        } catch let error as GitError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitError.gitUnavailable
        }
        if !result.isTruncated, result.timedOut {
            throw GitError.timedOut
        }
        return result
    }

    private func validateArgument(_ argument: String) throws {
        guard !argument.isEmpty, !argument.unicodeScalars.contains("\0") else {
            throw GitError.parseFailed
        }
    }

    private static func runOffMainActor<T: Sendable>(
        _ operation: @escaping (ProcessCancellation) throws -> T
    ) async throws -> T {
        let cancellation = ProcessCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    if cancellation.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let value = try operation(cancellation)
                        if cancellation.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: value)
                        }
                    } catch {
                        if cancellation.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func run(
        _ arguments: [String],
        maxBytes: Int,
        timeout: TimeInterval = defaultTimeout,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        cancellation: ProcessCancellation? = nil
    ) throws -> GitProcessResult {
        guard maxBytes >= 0 else { throw GitError.parseFailed }
        if cancellation?.isCancelled == true {
            throw CancellationError()
        }
        let process = Process()
        let stdout = Pipe()
        let readHandle = stdout.fileHandleForReading
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            isolatedEnvironmentOverrides
        ) { _, forced in forced }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        if let cancellation, !cancellation.attach(process) {
            throw CancellationError()
        }
        defer {
            cancellation?.detach()
            try? readHandle.close()
        }

        try process.run()
        try? stdout.fileHandleForWriting.close()

        if cancellation?.isCancelled == true {
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
            throw CancellationError()
        }

        let timeoutState = ProcessTimeoutState()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + max(0, timeout))
        timer.setEventHandler {
            timeoutState.markTimedOut()
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer {
            timer.cancel()
        }

        let readLimit = maxBytes < Int.max ? maxBytes + 1 : Int.max
        var data = Data()
        var isTruncated = false

        do {
            while data.count < readLimit {
                let toRead = min(readChunkSize, readLimit - data.count)
                guard let chunk = try readHandle.read(upToCount: toRead), !chunk.isEmpty else {
                    break
                }
                data.append(chunk)
            }
        } catch {
            if !timeoutState.isTimedOut && cancellation?.isCancelled != true {
                try? readHandle.close()
                if process.isRunning {
                    process.terminate()
                }
                process.waitUntilExit()
                throw error
            }
        }

        if data.count > maxBytes {
            isTruncated = true
            try? readHandle.close()
            if process.isRunning {
                process.terminate()
            }
        }

        process.waitUntilExit()

        if cancellation?.isCancelled == true {
            throw CancellationError()
        }

        return GitProcessResult(
            stdout: data,
            exitCode: process.terminationStatus,
            isTruncated: isTruncated,
            timedOut: timeoutState.isTimedOut
        )
    }
}
