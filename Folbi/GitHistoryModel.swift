import Combine
import Foundation

// COORD: repo://Folbi/GitHistoryModel.swift
// INPUT: 根文件夹 URL 与 GitRepositoryReader 的只读结果。
// OUTPUT: 仓库、分页提交、选择状态、变更文件与 patch 结果。
// POS: Git 会话状态的唯一 owner；不引用 WorkspaceModel，不写 .git 或工作区。
// TEST: repo://FolbiTests/GitHistoryModelTests.swift

enum GitPatchResult: Equatable {
    case content(String)
    case exceedsLimit
    case binary
    case mergeCommit
    case failure(GitError, retainedContent: String?)
}

@MainActor
final class GitHistoryModel: ObservableObject {
    /// PARAM: maximumPatchBytes，单文件 patch 的 UTF-8 字节上限，固定为 1 MiB（spec #42 §4）。
    /// FAIL: 超过上限返回 exceedsLimit，不回滚文件选择。
    /// TEST: repo://FolbiTests/GitHistoryModelTests.swift
    nonisolated static let maximumPatchBytes = GitRepositoryReader.maximumPatchBytes

    let repositoryURL: URL

    @Published private(set) var commits: [GitCommit] = []
    @Published private(set) var hasMoreCommits = true
    @Published private(set) var selectedCommit: GitCommit?
    @Published private(set) var changedFiles: [GitFileChange] = []
    @Published private(set) var selectedFile: GitFileChange?
    @Published private(set) var patchResult: GitPatchResult?
    @Published private(set) var commitsError: GitError?
    @Published private(set) var changedFilesError: GitError?
    @Published private(set) var isLoadingCommits = false
    @Published private(set) var isLoadingChangedFiles = false
    @Published private(set) var isLoadingPatch = false

    private let reader: GitRepositoryReader
    private let pageSize: Int
    private var commitsTask: Task<Void, Never>?
    private var commitsGeneration: UInt64 = 0
    private var changedFilesTask: Task<Void, Never>?
    private var changedFilesGeneration: UInt64 = 0
    private var patchTask: Task<Void, Never>?
    private var patchGeneration: UInt64 = 0

    init(
        repositoryURL: URL,
        reader: GitRepositoryReader = GitRepositoryReader(),
        pageSize: Int = 100
    ) {
        self.repositoryURL = repositoryURL.standardizedFileURL
        self.reader = reader
        self.pageSize = max(1, pageSize)
    }

    func cancelPendingOperations() {
        cancelCommitsTask()
        cancelChangedFilesTask()
        cancelPatchTask()
    }

    func waitForPendingTasks() async {
        await commitsTask?.value
        await changedFilesTask?.value
        await patchTask?.value
    }

    /// 每次进入历史视图时清空浏览状态，并只读取最新一页。
    func enterHistory() {
        cancelPendingOperations()
        commits = []
        hasMoreCommits = true
        selectedCommit = nil
        changedFiles = []
        selectedFile = nil
        patchResult = nil
        commitsError = nil
        changedFilesError = nil
        loadNextPage()
    }

    /// 用已加载数作为 skip 增量读取；失败时保留已有提交。
    func loadNextPage() {
        guard hasMoreCommits, !isLoadingCommits else { return }
        commitsGeneration &+= 1
        let generation = commitsGeneration
        let skip = commits.count
        let maxCount = pageSize
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        isLoadingCommits = true

        commitsTask = Task { [weak self] in
            do {
                let page = try await reader.commits(
                    in: repositoryURL,
                    skip: skip,
                    maxCount: maxCount
                )
                guard !Task.isCancelled, let self, self.commitsGeneration == generation else { return }
                self.commits.append(contentsOf: page)
                self.hasMoreCommits = page.count == maxCount
                self.commitsError = nil
                self.isLoadingCommits = false
                self.commitsTask = nil
            } catch is CancellationError {
                guard let self, self.commitsGeneration == generation else { return }
                self.isLoadingCommits = false
                self.commitsTask = nil
            } catch {
                guard !Task.isCancelled, let self, self.commitsGeneration == generation else { return }
                self.commitsError = self.gitError(error)
                self.isLoadingCommits = false
                self.commitsTask = nil
            }
        }
    }

    /// 选择提交后按需读取变更文件；空输出按合并提交占位处理。
    func selectCommit(_ commit: GitCommit?) {
        cancelChangedFilesTask()
        cancelPatchTask()
        selectedCommit = commit
        selectedFile = nil
        guard let commit else {
            isLoadingChangedFiles = false
            changedFiles = []
            patchResult = nil
            changedFilesError = nil
            return
        }

        changedFilesGeneration &+= 1
        let generation = changedFilesGeneration
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        isLoadingChangedFiles = true

        changedFilesTask = Task { [weak self] in
            do {
                let files = try await reader.changedFiles(of: commit.hash, in: repositoryURL)
                guard !Task.isCancelled, let self, self.changedFilesGeneration == generation else { return }
                self.changedFiles = files
                self.patchResult = files.isEmpty ? .mergeCommit : nil
                self.changedFilesError = nil
                self.isLoadingChangedFiles = false
                self.changedFilesTask = nil
            } catch is CancellationError {
                guard let self, self.changedFilesGeneration == generation else { return }
                self.isLoadingChangedFiles = false
                self.changedFilesTask = nil
            } catch {
                guard !Task.isCancelled, let self, self.changedFilesGeneration == generation else { return }
                self.changedFilesError = self.gitError(error)
                self.isLoadingChangedFiles = false
                self.changedFilesTask = nil
            }
        }
    }

    /// 选择文件后只读取该文件 patch；失败时把最近的文本内容带入失败结果。
    func selectFile(_ file: GitFileChange?) {
        cancelPatchTask()
        selectedFile = file
        guard let file, let commit = selectedCommit else {
            isLoadingPatch = false
            patchResult = nil
            return
        }

        let retainedContent: String? = switch patchResult {
        case .content(let text): text
        case .failure(_, let text): text
        default: nil
        }

        patchGeneration &+= 1
        let generation = patchGeneration
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        isLoadingPatch = true

        patchTask = Task { [weak self] in
            do {
                let patch = try await reader.patch(of: commit.hash, path: file.path, in: repositoryURL)
                guard !Task.isCancelled, let self, self.patchGeneration == generation else { return }
                self.patchResult = self.classify(patch)
                self.isLoadingPatch = false
                self.patchTask = nil
            } catch GitError.exceedsLimit {
                guard !Task.isCancelled, let self, self.patchGeneration == generation else { return }
                self.patchResult = .exceedsLimit
                self.isLoadingPatch = false
                self.patchTask = nil
            } catch is CancellationError {
                guard let self, self.patchGeneration == generation else { return }
                self.isLoadingPatch = false
                self.patchTask = nil
            } catch {
                guard !Task.isCancelled, let self, self.patchGeneration == generation else { return }
                self.patchResult = .failure(self.gitError(error), retainedContent: retainedContent)
                self.isLoadingPatch = false
                self.patchTask = nil
            }
        }
    }

    private func cancelCommitsTask() {
        commitsGeneration &+= 1
        commitsTask?.cancel()
        commitsTask = nil
        isLoadingCommits = false
    }

    private func cancelChangedFilesTask() {
        changedFilesGeneration &+= 1
        changedFilesTask?.cancel()
        changedFilesTask = nil
        isLoadingChangedFiles = false
    }

    private func cancelPatchTask() {
        patchGeneration &+= 1
        patchTask?.cancel()
        patchTask = nil
        isLoadingPatch = false
    }

    private func classify(_ patch: GitPatch) -> GitPatchResult {
        if patch.text.utf8.count > Self.maximumPatchBytes {
            return .exceedsLimit
        }
        if Self.containsBinaryMarker(in: patch.text) {
            return .binary
        }
        return patch.text.isEmpty ? .mergeCommit : .content(patch.text)
    }

    private static let binaryLinePrefix = Array("Binary files ".utf8)
    private static let binaryLineSuffix = Array(" differ".utf8)

    private static func containsBinaryMarker(in text: String) -> Bool {
        let utf8 = text.utf8
        let prefix = binaryLinePrefix
        let suffix = binaryLineSuffix
        var lineStart = utf8.startIndex

        while lineStart < utf8.endIndex {
            let lineEnd = utf8[lineStart...].firstIndex(of: 0x0A) ?? utf8.endIndex
            let line = utf8[lineStart..<lineEnd]
            if line.starts(with: prefix),
               let suffixStart = utf8.index(lineEnd, offsetBy: -suffix.count, limitedBy: lineStart),
               utf8[suffixStart..<lineEnd].elementsEqual(suffix) {
                return true
            }
            guard lineEnd < utf8.endIndex else { break }
            lineStart = utf8.index(after: lineEnd)
        }
        return false
    }

    private func gitError(_ error: Error) -> GitError {
        error as? GitError ?? .parseFailed
    }
}
