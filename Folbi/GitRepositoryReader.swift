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
struct GitRepositoryReader: Sendable {
    typealias Executor = @Sendable ([String]) async throws -> GitProcessResult
    typealias BoundedExecutor = @Sendable ([String], Int, TimeInterval) async throws -> GitProcessResult

    static let defaultTimeout: TimeInterval = 15
    static let maximumTopLevelBytes = 64 * 1_024
    static let maximumCommitsBytes = 4 * 1_024 * 1_024
    static let maximumChangedFilesBytes = 4 * 1_024 * 1_024
    static let maximumPatchBytes = 1_024 * 1_024

    private static let readChunkSize = 64 * 1_024
    private static let processQueue = DispatchQueue(
        label: "Folbi.GitRepositoryReader",
        qos: .userInitiated,
        attributes: .concurrent
    )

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
    private let runExecutor: BoundedExecutor

    init(timeout: TimeInterval = Self.defaultTimeout) {
        self.timeout = timeout
        self.runExecutor = { arguments, maxBytes, timeout in
            try await Self.run(
                arguments,
                maxBytes: maxBytes,
                timeout: timeout
            )
        }
    }

    init(timeout: TimeInterval = Self.defaultTimeout, boundedExecutor: @escaping BoundedExecutor) {
        self.timeout = timeout
        self.runExecutor = boundedExecutor
    }

    init(executor: @escaping Executor) {
        self.timeout = Self.defaultTimeout
        self.runExecutor = { arguments, _, _ in
            try await executor(arguments)
        }
    }

    /// 从目录向上识别仓库。执行或解析失败时 fail closed，返回 nil。
    func repositoryTopLevel(of directory: URL) async -> URL? {
        guard let result = try? await execute([
            "-C", directory.path,
            "rev-parse", "--show-toplevel",
        ], maxBytes: Self.maximumTopLevelBytes),
              !result.isTruncated
        else {
            return nil
        }
        return try? GitOutputParser.repositoryTopLevel(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 分页读取提交。skip 必须非负，maxCount 必须为正数。
    func commits(in repository: URL, skip: Int, maxCount: Int) async throws -> [GitCommit] {
        guard skip >= 0, maxCount > 0 else { throw GitError.parseFailed }
        let result = try await execute([
            "-C", repository.path,
            "log",
            "--format=%H%x00%an%x00%ae%x00%aI%x00%s",
            "-z",
            "--max-count=\(maxCount)",
            "--skip=\(skip)",
        ], maxBytes: Self.maximumCommitsBytes)
        guard !result.isTruncated else { throw GitError.exceedsLimit }
        return try GitOutputParser.commits(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 读取一个提交的变更文件。根提交按对空树的创建事件处理。
    /// PARAM: `-M` 启用 Git 默认重命名检测，输出由 parser 映射为 renamed 与 previousPath。
    func changedFiles(of hash: String, in repository: URL) async throws -> [GitFileChange] {
        try validateHash(hash)
        let result = try await execute([
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "-M", "--no-commit-id", "--root", "--name-status", "-z", hash,
        ], maxBytes: Self.maximumChangedFilesBytes)
        guard !result.isTruncated else { throw GitError.exceedsLimit }
        return try GitOutputParser.changedFiles(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 读取一个提交或其中一个文件的 unified patch。
    func patch(of hash: String, path: String?, in repository: URL) async throws -> GitPatch {
        try validateHash(hash)
        var arguments = [
            "--literal-pathspecs",
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "--no-commit-id", "--root", "-p", hash,
        ]
        if let path {
            try validateArgument(path)
            arguments += ["--", path]
        }
        let result = try await execute(arguments, maxBytes: Self.maximumPatchBytes)
        return try GitOutputParser.patch(
            stdout: result.stdout,
            exitCode: result.exitCode,
            isTruncated: result.isTruncated,
            maximumBytes: Self.maximumPatchBytes
        )
    }

    private func execute(
        _ arguments: [String],
        maxBytes: Int
    ) async throws -> GitProcessResult {
        try Task.checkCancellation()
        let result: GitProcessResult
        do {
            result = try await runExecutor(Self.isolatedConfigArguments + arguments, maxBytes, timeout)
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

    private func validateHash(_ hash: String) throws {
        guard (hash.count == 40 || hash.count == 64), hash.allSatisfy(\.isHexDigit) else {
            throw GitError.parseFailed
        }
    }

    static func run(
        _ arguments: [String],
        maxBytes: Int = maximumPatchBytes,
        timeout: TimeInterval = defaultTimeout,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/git")
    ) async throws -> GitProcessResult {
        guard maxBytes >= 0 else { throw GitError.parseFailed }
        try Task.checkCancellation()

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

        let state = ProcessCancellationState(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.register(continuation: continuation) else {
                    try? readHandle.close()
                    continuation.resume(throwing: CancellationError())
                    return
                }

                Self.processQueue.async {
                    let terminationGroup = DispatchGroup()
                    terminationGroup.enter()
                    process.terminationHandler = { _ in
                        terminationGroup.leave()
                    }

                    let launchResult = state.launchProcess()
                    switch launchResult {
                    case .cancelled:
                        process.terminationHandler = nil
                        terminationGroup.leave()
                        try? readHandle.close()
                        state.takeContinuation()?.resume(throwing: CancellationError())
                        return
                    case .failed(let error):
                        process.terminationHandler = nil
                        terminationGroup.leave()
                        try? readHandle.close()
                        state.takeContinuation()?.resume(throwing: error)
                        return
                    case .launched:
                        break
                    }

                    try? stdout.fileHandleForWriting.close()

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

                    let readLimit = maxBytes < Int.max ? maxBytes + 1 : Int.max
                    var data = Data()
                    var isTruncated = false
                    var readError: Error?

                    do {
                        while data.count < readLimit {
                            let toRead = min(Self.readChunkSize, readLimit - data.count)
                            guard let chunk = try readHandle.read(upToCount: toRead), !chunk.isEmpty else {
                                break
                            }
                            data.append(chunk)
                        }
                    } catch {
                        if !timeoutState.isTimedOut && !state.cancelled {
                            if process.isRunning {
                                process.terminate()
                            }
                            readError = error
                        }
                    }

                    if data.count > maxBytes {
                        isTruncated = true
                        try? readHandle.close()
                        if process.isRunning {
                            process.terminate()
                        }
                    } else {
                        try? readHandle.close()
                    }

                    let capturedData = data
                    let capturedTruncated = isTruncated
                    let capturedReadError = readError
                    terminationGroup.notify(queue: Self.processQueue) {
                        timer.cancel()
                        let (continuation, wasCancelled) = state.complete()
                        if wasCancelled {
                            continuation?.resume(throwing: CancellationError())
                        } else if let capturedReadError, !timeoutState.isTimedOut {
                            continuation?.resume(throwing: capturedReadError)
                        } else {
                            continuation?.resume(
                                returning: GitProcessResult(
                                    stdout: capturedData,
                                    exitCode: process.terminationStatus,
                                    isTruncated: capturedTruncated,
                                    timedOut: timeoutState.isTimedOut
                                )
                            )
                        }
                    }
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

private final class ProcessCancellationState: @unchecked Sendable {
    enum LaunchResult {
        case launched
        case cancelled
        case failed(Error)
    }

    private let lock = NSLock()
    private let process: Process
    private var continuation: CheckedContinuation<GitProcessResult, Error>?
    private var isCancelled = false
    private var hasStarted = false

    init(process: Process) {
        self.process = process
    }

    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }

    func register(continuation: CheckedContinuation<GitProcessResult, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return false
        }
        self.continuation = continuation
        return true
    }

    func launchProcess() -> LaunchResult {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return .cancelled
        }
        do {
            try process.run()
            hasStarted = true
            return .launched
        } catch {
            return .failed(error)
        }
    }

    func takeContinuation() -> CheckedContinuation<GitProcessResult, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let current = continuation
        continuation = nil
        return current
    }

    func complete() -> (CheckedContinuation<GitProcessResult, Error>?, Bool) {
        lock.lock()
        defer { lock.unlock() }
        let current = continuation
        continuation = nil
        return (current, isCancelled)
    }

    func cancel() {
        var continuationToCancel: CheckedContinuation<GitProcessResult, Error>?
        var shouldTerminate = false
        lock.lock()
        isCancelled = true
        if hasStarted {
            shouldTerminate = process.isRunning
        } else {
            continuationToCancel = continuation
            continuation = nil
        }
        lock.unlock()

        if shouldTerminate {
            process.terminate()
        }
        continuationToCancel?.resume(throwing: CancellationError())
    }
}
