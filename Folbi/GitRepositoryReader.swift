import Foundation
import libgit2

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

struct GitCommit: Equatable, Sendable {
    let hash: String
    let authorName: String
    let authorEmail: String
    let authorDate: Date
    let subject: String
    let parentCount: Int

    var isMergeCommit: Bool { parentCount > 1 }

    init(
        hash: String,
        authorName: String,
        authorEmail: String,
        authorDate: Date,
        subject: String,
        parentCount: Int = 1
    ) {
        self.hash = hash
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.authorDate = authorDate
        self.subject = subject
        self.parentCount = parentCount
    }
}

struct GitFileChange: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case added
        case modified
        case deleted
        case renamed
        case copied
    }

    let status: Status
    let path: String
    let previousPath: String?

    init(status: Status, path: String, previousPath: String? = nil) {
        self.status = status
        self.path = path
        self.previousPath = previousPath
    }
}

struct GitPatch: Equatable, Sendable {
    let text: String
    let isLossyDecoded: Bool
    let rawByteCount: Int

    init(text: String, isLossyDecoded: Bool = false, rawByteCount: Int? = nil) {
        self.text = text
        self.isLossyDecoded = isLossyDecoded
        self.rawByteCount = rawByteCount ?? text.utf8.count
    }
}

private enum LibGit2Runtime {
    static let initialized: Bool = git_libgit2_init() >= 0
}

private final class PatchStreamContext {
    var data = Data()
    let maximumBytes: Int
    let expectedPath: String?
    let expectedPreviousPath: String?
    var exceededLimit = false
    var wasCancelled = false

    init(maximumBytes: Int, expectedPath: String? = nil, expectedPreviousPath: String? = nil) {
        self.maximumBytes = maximumBytes
        self.expectedPath = expectedPath
        self.expectedPreviousPath = expectedPreviousPath
    }
}

actor GitRepositoryReader {
    static let maximumPatchBytes = 1_024 * 1_024

    private let maximumPatchBytes: Int
    private let beforeOperation: (@Sendable (String) async throws -> Void)?

    init(
        maximumPatchBytes: Int = GitRepositoryReader.maximumPatchBytes,
        beforeOperation: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.maximumPatchBytes = maximumPatchBytes
        self.beforeOperation = beforeOperation
    }

    func repositoryTopLevel(of directory: URL) async -> URL? {
        if let beforeOperation {
            do {
                try await beforeOperation("discover:\(directory.path)")
            } catch {
                return nil
            }
        }
        guard !Task.isCancelled, LibGit2Runtime.initialized else { return nil }

        var discovered = git_buf(ptr: nil, reserved: 0, size: 0)
        defer { git_buf_dispose(&discovered) }

        guard git_repository_discover(&discovered, directory.path, 0, nil) == Int32(GIT_OK.rawValue),
              let discoveredPath = discovered.ptr
        else {
            return nil
        }

        var repo: OpaquePointer?
        guard git_repository_open(&repo, discoveredPath) == Int32(GIT_OK.rawValue),
              let repo
        else {
            return nil
        }
        defer { git_repository_free(repo) }

        guard let workdirPtr = git_repository_workdir(repo) else {
            return nil
        }

        let workdirURL = URL(fileURLWithPath: String(cString: workdirPtr), isDirectory: true).standardizedFileURL
        return Self.preferredTopLevelURL(workdirURL: workdirURL, startingAt: directory)
    }

    func commits(in repository: URL, skip: Int, maxCount: Int) async throws -> [GitCommit] {
        guard skip >= 0, maxCount > 0 else { throw GitError.parseFailed }
        try Task.checkCancellation()
        if let beforeOperation {
            try await beforeOperation("commits")
        }
        try Task.checkCancellation()

        let repo = try Self.openRepository(at: repository)
        defer { git_repository_free(repo) }

        let unborn = git_repository_head_unborn(repo)
        if unborn == 1 {
            return []
        }
        if unborn < 0 {
            throw GitError.parseFailed
        }

        var walk: OpaquePointer?
        guard git_revwalk_new(&walk, repo) == Int32(GIT_OK.rawValue), let walk else {
            throw GitError.parseFailed
        }
        defer { git_revwalk_free(walk) }

        git_revwalk_sorting(walk, UInt32(GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue))

        let pushStatus = git_revwalk_push_head(walk)
        if pushStatus == Int32(GIT_EUNBORNBRANCH.rawValue) {
            return []
        }
        guard pushStatus == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }

        var commits: [GitCommit] = []
        commits.reserveCapacity(min(maxCount, 128))
        var skipped = 0
        var oid = git_oid()

        while commits.count < maxCount {
            try Task.checkCancellation()
            let nextStatus = git_revwalk_next(&oid, walk)
            if nextStatus == Int32(GIT_ITEROVER.rawValue) {
                break
            }
            guard nextStatus == Int32(GIT_OK.rawValue) else {
                throw GitError.parseFailed
            }

            if skipped < skip {
                skipped += 1
                continue
            }

            var commit: OpaquePointer?
            guard git_commit_lookup(&commit, repo, &oid) == Int32(GIT_OK.rawValue), let commit else {
                throw GitError.parseFailed
            }
            defer { git_commit_free(commit) }

            let hash = Self.formatOID(&oid)
            let authorPtr = git_commit_author(commit)
            let authorName = authorPtr?.pointee.name.map { String(cString: $0) } ?? ""
            let authorEmail = authorPtr?.pointee.email.map { String(cString: $0) } ?? ""
            let authorTime = authorPtr?.pointee.when.time ?? 0
            let authorDate = Date(timeIntervalSince1970: TimeInterval(authorTime))
            let subject: String
            if let summaryPtr = git_commit_summary(commit) {
                subject = String(cString: summaryPtr)
            } else if let messagePtr = git_commit_message(commit) {
                let message = String(cString: messagePtr)
                subject = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                    .first.map(String.init) ?? ""
            } else {
                subject = ""
            }

            let parentCount = Int(git_commit_parentcount(commit))

            commits.append(GitCommit(
                hash: hash,
                authorName: authorName,
                authorEmail: authorEmail,
                authorDate: authorDate,
                subject: subject,
                parentCount: parentCount
            ))
        }

        return commits
    }

    func changedFiles(of hash: String, in repository: URL) async throws -> [GitFileChange] {
        try Self.validateHash(hash)
        try Task.checkCancellation()
        if let beforeOperation {
            try await beforeOperation("changedFiles")
        }
        try Task.checkCancellation()

        let repo = try Self.openRepository(at: repository)
        defer { git_repository_free(repo) }

        let commit = try Self.lookupCommit(hash: hash, in: repo)
        defer { git_commit_free(commit) }

        let parentCount = git_commit_parentcount(commit)
        if parentCount > 1 {
            return []
        }

        let (oldTree, newTree) = try Self.commitTrees(of: commit, parentCount: parentCount)
        defer {
            if let oldTree { git_tree_free(oldTree) }
            git_tree_free(newTree)
        }

        var diffOptions = git_diff_options()
        guard git_diff_options_init(&diffOptions, UInt32(GIT_DIFF_OPTIONS_VERSION)) == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }
        diffOptions.flags |= UInt32(GIT_DIFF_INCLUDE_TYPECHANGE.rawValue)

        var diff: OpaquePointer?
        guard git_diff_tree_to_tree(&diff, repo, oldTree, newTree, &diffOptions) == Int32(GIT_OK.rawValue),
              let diff
        else {
            throw GitError.parseFailed
        }
        defer { git_diff_free(diff) }

        try Task.checkCancellation()

        var findOptions = git_diff_find_options()
        guard git_diff_find_options_init(&findOptions, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION)) == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }
        findOptions.flags = UInt32(GIT_DIFF_FIND_RENAMES.rawValue)
        guard git_diff_find_similar(diff, &findOptions) == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }

        let deltaCount = git_diff_num_deltas(diff)
        var changes: [GitFileChange] = []
        changes.reserveCapacity(deltaCount)

        for index in 0..<deltaCount {
            try Task.checkCancellation()
            guard let deltaPtr = git_diff_get_delta(diff, index) else {
                throw GitError.parseFailed
            }
            let delta = deltaPtr.pointee
            let oldPath = delta.old_file.path.map { String(cString: $0) }
            let newPath = delta.new_file.path.map { String(cString: $0) }

            switch delta.status {
            case GIT_DELTA_ADDED:
                guard let path = newPath, !path.isEmpty else { throw GitError.parseFailed }
                changes.append(GitFileChange(status: .added, path: path))
            case GIT_DELTA_DELETED:
                guard let path = oldPath, !path.isEmpty else { throw GitError.parseFailed }
                changes.append(GitFileChange(status: .deleted, path: path))
            case GIT_DELTA_MODIFIED, GIT_DELTA_TYPECHANGE:
                guard let path = newPath ?? oldPath, !path.isEmpty else { throw GitError.parseFailed }
                changes.append(GitFileChange(status: .modified, path: path))
            case GIT_DELTA_RENAMED:
                guard let path = newPath, !path.isEmpty,
                      let previousPath = oldPath, !previousPath.isEmpty
                else {
                    throw GitError.parseFailed
                }
                changes.append(GitFileChange(status: .renamed, path: path, previousPath: previousPath))
            case GIT_DELTA_COPIED:
                guard let path = newPath, !path.isEmpty,
                      let previousPath = oldPath, !previousPath.isEmpty
                else {
                    throw GitError.parseFailed
                }
                changes.append(GitFileChange(status: .copied, path: path, previousPath: previousPath))
            default:
                continue
            }
        }

        return changes
    }

    func patch(
        of hash: String,
        path: String?,
        previousPath: String? = nil,
        in repository: URL,
        maxBytes: Int? = nil
    ) async throws -> GitPatch {
        try Self.validateHash(hash)
        let limit = maxBytes ?? maximumPatchBytes
        guard limit >= 0 else { throw GitError.parseFailed }
        if path == nil, previousPath != nil {
            throw GitError.parseFailed
        }
        if let path {
            try Self.validatePath(path)
        }
        if let previousPath {
            try Self.validatePath(previousPath)
        }
        try Task.checkCancellation()
        if let beforeOperation {
            let tag = path.map { "patch:\($0)" } ?? "patch"
            try await beforeOperation(tag)
        }
        try Task.checkCancellation()

        let repo = try Self.openRepository(at: repository)
        defer { git_repository_free(repo) }

        let commit = try Self.lookupCommit(hash: hash, in: repo)
        defer { git_commit_free(commit) }

        let parentCount = git_commit_parentcount(commit)
        if parentCount > 1 {
            return GitPatch(text: "", isLossyDecoded: false, rawByteCount: 0)
        }

        let (oldTree, newTree) = try Self.commitTrees(of: commit, parentCount: parentCount)
        defer {
            if let oldTree { git_tree_free(oldTree) }
            git_tree_free(newTree)
        }

        var diffOptions = git_diff_options()
        guard git_diff_options_init(&diffOptions, UInt32(GIT_DIFF_OPTIONS_VERSION)) == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }
        diffOptions.flags |= UInt32(GIT_DIFF_INCLUDE_TYPECHANGE.rawValue)

        var diff: OpaquePointer?
        if let path {
            diffOptions.flags |= UInt32(GIT_DIFF_DISABLE_PATHSPEC_MATCH.rawValue)
            let rawPaths: [String]
            if let previousPath, previousPath != path {
                rawPaths = [previousPath, path]
            } else {
                rawPaths = [path]
            }
            var cPaths: [UnsafeMutablePointer<CChar>?] = []
            cPaths.reserveCapacity(rawPaths.count)
            defer {
                for pointer in cPaths {
                    free(pointer)
                }
            }
            for rawPath in rawPaths {
                guard let duplicated = strdup(rawPath) else {
                    throw GitError.parseFailed
                }
                cPaths.append(duplicated)
            }
            let diffStatus: Int32 = cPaths.withUnsafeMutableBufferPointer { buffer in
                diffOptions.pathspec = git_strarray(strings: buffer.baseAddress, count: buffer.count)
                return git_diff_tree_to_tree(&diff, repo, oldTree, newTree, &diffOptions)
            }
            guard diffStatus == Int32(GIT_OK.rawValue), diff != nil else {
                throw GitError.parseFailed
            }
        } else {
            guard git_diff_tree_to_tree(&diff, repo, oldTree, newTree, &diffOptions) == Int32(GIT_OK.rawValue),
                  diff != nil
            else {
                throw GitError.parseFailed
            }
        }
        guard let diff else { throw GitError.parseFailed }
        defer { git_diff_free(diff) }

        if previousPath != nil {
            try Task.checkCancellation()
            var findOptions = git_diff_find_options()
            guard git_diff_find_options_init(&findOptions, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION)) == Int32(GIT_OK.rawValue) else {
                throw GitError.parseFailed
            }
            findOptions.flags = UInt32(GIT_DIFF_FIND_RENAMES.rawValue)
            guard git_diff_find_similar(diff, &findOptions) == Int32(GIT_OK.rawValue) else {
                throw GitError.parseFailed
            }
        }

        let context = PatchStreamContext(
            maximumBytes: limit,
            expectedPath: previousPath == nil ? nil : path,
            expectedPreviousPath: previousPath
        )
        let printCallback: git_diff_line_cb = { deltaPtr, _, linePtr, payload in
            guard let linePtr, let payload else {
                return Int32(GIT_OK.rawValue)
            }
            let stream = Unmanaged<PatchStreamContext>.fromOpaque(payload).takeUnretainedValue()
            if Task.isCancelled {
                stream.wasCancelled = true
                return Int32(GIT_EUSER.rawValue)
            }
            if let expectedPath = stream.expectedPath,
               let expectedPreviousPath = stream.expectedPreviousPath {
                guard let delta = deltaPtr?.pointee,
                      let oldPathPtr = delta.old_file.path,
                      let newPathPtr = delta.new_file.path,
                      String(cString: oldPathPtr) == expectedPreviousPath,
                      String(cString: newPathPtr) == expectedPath
                else {
                    return Int32(GIT_OK.rawValue)
                }
            }

            let line = linePtr.pointee
            let origin = line.origin
            let needsPrefix =
                origin == CChar(truncatingIfNeeded: GIT_DIFF_LINE_ADDITION.rawValue) ||
                origin == CChar(truncatingIfNeeded: GIT_DIFF_LINE_DELETION.rawValue) ||
                origin == CChar(truncatingIfNeeded: GIT_DIFF_LINE_CONTEXT.rawValue)
            let contentLength = Int(line.content_len)
            let incomingBytes = (needsPrefix ? 1 : 0) + contentLength

            if stream.data.count + incomingBytes > stream.maximumBytes {
                stream.exceededLimit = true
                return Int32(GIT_EUSER.rawValue)
            }

            if needsPrefix {
                stream.data.append(UInt8(bitPattern: origin))
            }
            if contentLength > 0, let contentPtr = line.content {
                contentPtr.withMemoryRebound(to: UInt8.self, capacity: contentLength) { bytes in
                    stream.data.append(bytes, count: contentLength)
                }
            }

            return Int32(GIT_OK.rawValue)
        }

        let printStatus = git_diff_print(
            diff,
            GIT_DIFF_FORMAT_PATCH,
            printCallback,
            Unmanaged.passUnretained(context).toOpaque()
        )

        if context.wasCancelled {
            throw CancellationError()
        }
        if context.exceededLimit {
            throw GitError.exceedsLimit
        }
        guard printStatus == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }
        if let text = String(data: context.data, encoding: .utf8) {
            return GitPatch(text: text, isLossyDecoded: false, rawByteCount: context.data.count)
        }
        let lossyText = String(decoding: context.data, as: UTF8.self)
        return GitPatch(text: lossyText, isLossyDecoded: true, rawByteCount: context.data.count)
    }

    private static func openRepository(at url: URL) throws -> OpaquePointer {
        guard LibGit2Runtime.initialized else {
            throw GitError.gitUnavailable
        }
        var repo: OpaquePointer?
        let status = git_repository_open(&repo, url.path)
        if status == Int32(GIT_ENOTFOUND.rawValue) {
            throw GitError.notRepository
        }
        guard status == Int32(GIT_OK.rawValue), let repo else {
            throw GitError.parseFailed
        }
        return repo
    }

    private static func lookupCommit(hash: String, in repo: OpaquePointer) throws -> OpaquePointer {
        var oid = git_oid()
        guard git_oid_fromstr(&oid, hash) == Int32(GIT_OK.rawValue) else {
            throw GitError.parseFailed
        }
        var commit: OpaquePointer?
        guard git_commit_lookup(&commit, repo, &oid) == Int32(GIT_OK.rawValue), let commit else {
            throw GitError.parseFailed
        }
        return commit
    }

    private static func commitTrees(
        of commit: OpaquePointer,
        parentCount: UInt32
    ) throws -> (oldTree: OpaquePointer?, newTree: OpaquePointer) {
        var newTree: OpaquePointer?
        guard git_commit_tree(&newTree, commit) == Int32(GIT_OK.rawValue), let newTree else {
            throw GitError.parseFailed
        }

        if parentCount == 0 {
            return (nil, newTree)
        }

        var parentCommit: OpaquePointer?
        guard git_commit_parent(&parentCommit, commit, 0) == Int32(GIT_OK.rawValue), let parentCommit else {
            git_tree_free(newTree)
            throw GitError.parseFailed
        }
        defer { git_commit_free(parentCommit) }

        var oldTree: OpaquePointer?
        guard git_commit_tree(&oldTree, parentCommit) == Int32(GIT_OK.rawValue), let oldTree else {
            git_tree_free(newTree)
            throw GitError.parseFailed
        }
        return (oldTree, newTree)
    }

    private static func formatOID(_ oid: inout git_oid) -> String {
        var buffer = [CChar](repeating: 0, count: Int(GIT_OID_MAX_HEXSIZE) + 1)
        _ = git_oid_tostr(&buffer, buffer.count, &oid)
        return String(cString: buffer)
    }

    private static func preferredTopLevelURL(workdirURL: URL, startingAt directory: URL) -> URL {
        let resolvedWorkdir = workdirURL.resolvingSymlinksInPath()
        var candidate = directory.standardizedFileURL
        while true {
            if candidate.resolvingSymlinksInPath() == resolvedWorkdir {
                return candidate
            }
            let parent = candidate.deletingLastPathComponent()
            if parent == candidate {
                return workdirURL
            }
            candidate = parent
        }
    }

    private static func validatePath(_ path: String) throws {
        guard !path.isEmpty, !path.unicodeScalars.contains("\0") else {
            throw GitError.parseFailed
        }
    }

    private static func validateHash(_ hash: String) throws {
        guard (hash.count == 40 || hash.count == 64), hash.allSatisfy(\.isHexDigit) else {
            throw GitError.parseFailed
        }
    }
}
