import Foundation

// COORD: repo://Folbi/GitRepositoryReader.swift
// INPUT: /usr/bin/git 与 repo://docs/adr/0003-git-cli-over-binding-library.md 的只读命令合同。
// OUTPUT: 仓库顶层、提交、变更文件、patch 或稳定的 GitError。
// POS: Git CLI 跨进程门面；不拥有 Git 会话状态，不写 .git 或工作区。
// TEST: repo://FolbiTests/GitRepositoryReaderTests.swift

enum GitError: Error, Equatable, LocalizedError {
    case gitUnavailable
    case notRepository
    case parseFailed

    var errorDescription: String? {
        switch self {
        case .gitUnavailable:
            return "Git 不可用。"
        case .notRepository:
            return "文件夹不在 Git 仓库中。"
        case .parseFailed:
            return "无法读取 Git 历史。"
        }
    }
}

struct GitProcessResult {
    let stdout: Data
    let exitCode: Int32
    let isTruncated: Bool

    init(stdout: Data, exitCode: Int32, isTruncated: Bool = false) {
        self.stdout = stdout
        self.exitCode = exitCode
        self.isTruncated = isTruncated
    }
}

/// git CLI 的只读门面。它只执行仓库识别、提交列表、变更文件和 patch 命令。
/// 测试坐标：repo://FolbiTests/GitRepositoryReaderTests.swift。
struct GitRepositoryReader {
    typealias Executor = ([String]) throws -> GitProcessResult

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

    private let boundedExecutor: ([String], Int?) throws -> GitProcessResult

    init() {
        boundedExecutor = Self.run(_:maxBytes:)
    }

    init(executor: @escaping Executor) {
        boundedExecutor = { arguments, _ in
            try executor(arguments)
        }
    }

    /// 从目录向上识别仓库。执行或解析失败时 fail closed，返回 nil。
    func repositoryTopLevel(of directory: URL) -> URL? {
        guard let result = try? execute([
            "-C", directory.path,
            "rev-parse", "--show-toplevel",
        ]) else {
            return nil
        }
        return try? GitOutputParser.repositoryTopLevel(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 分页读取提交。skip 必须非负，maxCount 必须为正数。
    func commits(in repository: URL, skip: Int, maxCount: Int) throws -> [GitCommit] {
        guard skip >= 0, maxCount > 0 else { throw GitError.parseFailed }
        let result = try execute([
            "-C", repository.path,
            "log",
            "--format=%H%x00%an%x00%ae%x00%aI%x00%s",
            "-z",
            "--max-count=\(maxCount)",
            "--skip=\(skip)",
        ])
        return try GitOutputParser.commits(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 读取一个提交的变更文件。根提交按对空树的创建事件处理。
    /// PARAM: `-M` 启用 Git 默认重命名检测，输出由 parser 映射为 renamed 与 previousPath。
    func changedFiles(of hash: String, in repository: URL) throws -> [GitFileChange] {
        try validateHash(hash)
        let result = try execute([
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "-M", "--no-commit-id", "--root", "--name-status", "-z", hash,
        ])
        return try GitOutputParser.changedFiles(stdout: result.stdout, exitCode: result.exitCode)
    }

    /// 读取一个提交或其中一个文件的 unified patch。
    func patch(of hash: String, path: String?, in repository: URL, maxBytes: Int? = nil) throws -> GitPatch {
        try validateHash(hash)
        if let maxBytes {
            guard maxBytes >= 0 else { throw GitError.parseFailed }
        }
        var arguments = [
            "--literal-pathspecs",
            "-C", repository.path,
            "diff-tree", "--no-ext-diff", "--no-textconv", "-r", "--no-commit-id", "--root", "-p", hash,
        ]
        if let path {
            try validateArgument(path)
            arguments += ["--", path]
        }
        let result = try execute(arguments, maxBytes: maxBytes)
        return try GitOutputParser.patch(
            stdout: result.stdout,
            exitCode: result.exitCode,
            maxBytes: maxBytes,
            isTruncated: result.isTruncated
        )
    }

    private func execute(_ arguments: [String], maxBytes: Int? = nil) throws -> GitProcessResult {
        do {
            return try boundedExecutor(Self.isolatedConfigArguments + arguments, maxBytes)
        } catch let error as GitError {
            throw error
        } catch {
            throw GitError.gitUnavailable
        }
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

    private static func run(_ arguments: [String], maxBytes: Int? = nil) throws -> GitProcessResult {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            isolatedEnvironmentOverrides
        ) { _, forced in forced }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()

        let reader = stdout.fileHandleForReading
        guard let maxBytes, maxBytes < Int.max else {
            let data = reader.readDataToEndOfFile()
            process.waitUntilExit()
            return GitProcessResult(stdout: data, exitCode: process.terminationStatus)
        }

        let chunkSize = 64 * 1024
        var data = Data()
        data.reserveCapacity(min(maxBytes + 1, chunkSize))
        var isTruncated = false

        do {
            while true {
                let remaining = (maxBytes + 1) - data.count
                let nextReadCount = min(chunkSize, remaining)
                guard let chunk = try reader.read(upToCount: nextReadCount), !chunk.isEmpty else {
                    break
                }
                data.append(chunk)
                if data.count > maxBytes {
                    isTruncated = true
                    break
                }
            }
        } catch {
            try? reader.close()
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
            throw error
        }

        try? reader.close()
        if isTruncated {
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
            return GitProcessResult(stdout: Data(), exitCode: process.terminationStatus, isTruncated: true)
        }

        process.waitUntilExit()
        return GitProcessResult(stdout: data, exitCode: process.terminationStatus, isTruncated: false)
    }
}
