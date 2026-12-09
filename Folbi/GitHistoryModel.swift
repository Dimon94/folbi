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
    private var changedFilesTask: Task<Void, Never>?
    private var patchTask: Task<Void, Never>?
    private var commitsGeneration: UInt64 = 0
    private var changedFilesGeneration: UInt64 = 0
    private var patchGeneration: UInt64 = 0

    init?(repositoryURL: URL, pageSize: Int = 100, reader: GitRepositoryReader = GitRepositoryReader()) {
        guard pageSize > 0 else { return nil }
        self.repositoryURL = repositoryURL.standardizedFileURL
        self.pageSize = pageSize
        self.reader = reader
    }

    init?(rootFolderURL: URL, pageSize: Int = 100, reader: GitRepositoryReader = GitRepositoryReader()) async {
        guard pageSize > 0 else { return nil }
        guard let repositoryURL = await reader.repositoryTopLevel(of: rootFolderURL) else { return nil }
        self.repositoryURL = repositoryURL
        self.pageSize = pageSize
        self.reader = reader
    }

    func cancelPendingTasks() {
        commitsGeneration &+= 1
        changedFilesGeneration &+= 1
        patchGeneration &+= 1
        commitsTask?.cancel()
        commitsTask = nil
        changedFilesTask?.cancel()
        changedFilesTask = nil
        patchTask?.cancel()
        patchTask = nil
        isLoadingCommits = false
        isLoadingChangedFiles = false
        isLoadingPatch = false
    }

    func waitForPendingTasks() async {
        await commitsTask?.value
        await changedFilesTask?.value
        await patchTask?.value
    }

    /// 每次进入历史视图时清空浏览状态，并只读取最新一页。
    func enterHistory() {
        cancelPendingTasks()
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
        guard hasMoreCommits, !isLoadingCommits, commitsTask == nil else { return }
        let generation = commitsGeneration
        let skip = commits.count
        let repositoryURL = self.repositoryURL
        let pageSize = self.pageSize
        let reader = self.reader
        isLoadingCommits = true

        commitsTask = Task { [weak self] in
            do {
                let page = try await reader.commits(
                    in: repositoryURL,
                    skip: skip,
                    maxCount: pageSize
                )
                guard let self, !Task.isCancelled, self.commitsGeneration == generation else { return }
                self.commitsTask = nil
                self.isLoadingCommits = false
                self.commits.append(contentsOf: page)
                self.hasMoreCommits = page.count == pageSize
                self.commitsError = nil
            } catch is CancellationError {
                if let self, self.commitsGeneration == generation {
                    self.commitsTask = nil
                    self.isLoadingCommits = false
                }
            } catch {
                guard let self, !Task.isCancelled, self.commitsGeneration == generation else { return }
                self.commitsTask = nil
                self.isLoadingCommits = false
                self.commitsError = self.gitError(error)
            }
        }
    }

    func retryCommits() {
        commitsError = nil
        loadNextPage()
    }

    /// 选择提交后按需读取变更文件；空输出按合并提交占位处理。
    func selectCommit(_ commit: GitCommit?) {
        changedFilesGeneration &+= 1
        patchGeneration &+= 1
        changedFilesTask?.cancel()
        changedFilesTask = nil
        patchTask?.cancel()
        patchTask = nil
        isLoadingChangedFiles = false
        isLoadingPatch = false

        selectedCommit = commit
        selectedFile = nil
        guard let commit else {
            changedFiles = []
            patchResult = nil
            changedFilesError = nil
            return
        }

        let generation = changedFilesGeneration
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        isLoadingChangedFiles = true

        changedFilesTask = Task { [weak self] in
            do {
                let files = try await reader.changedFiles(of: commit.hash, in: repositoryURL)
                guard let self, !Task.isCancelled, self.changedFilesGeneration == generation else { return }
                self.changedFilesTask = nil
                self.isLoadingChangedFiles = false
                self.changedFiles = files
                self.patchResult = files.isEmpty ? .mergeCommit : nil
                self.changedFilesError = nil
            } catch is CancellationError {
                if let self, self.changedFilesGeneration == generation {
                    self.changedFilesTask = nil
                    self.isLoadingChangedFiles = false
                }
            } catch {
                guard let self, !Task.isCancelled, self.changedFilesGeneration == generation else { return }
                self.changedFilesTask = nil
                self.isLoadingChangedFiles = false
                self.changedFilesError = self.gitError(error)
            }
        }
    }

    func retryChangedFiles() {
        guard let commit = selectedCommit else { return }
        changedFilesError = nil
        selectCommit(commit)
    }

    /// 选择文件后只读取该文件 patch；失败时把最近的文本内容带入失败结果。
    func selectFile(_ file: GitFileChange?) {
        patchGeneration &+= 1
        patchTask?.cancel()
        patchTask = nil
        isLoadingPatch = false

        selectedFile = file
        guard let file, let commit = selectedCommit else {
            patchResult = nil
            return
        }

        let retainedContent: String? = switch patchResult {
        case .content(let text): text
        case .failure(_, let text): text
        default: nil
        }

        let generation = patchGeneration
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        isLoadingPatch = true

        patchTask = Task { [weak self] in
            do {
                let patch = try await reader.patch(of: commit.hash, path: file.path, in: repositoryURL)
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchTask = nil
                self.isLoadingPatch = false
                self.patchResult = self.classify(patch)
            } catch GitError.exceedsLimit {
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchTask = nil
                self.isLoadingPatch = false
                self.patchResult = .exceedsLimit
            } catch is CancellationError {
                if let self, self.patchGeneration == generation {
                    self.patchTask = nil
                    self.isLoadingPatch = false
                }
            } catch {
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchTask = nil
                self.isLoadingPatch = false
                self.patchResult = .failure(self.gitError(error), retainedContent: retainedContent)
            }
        }
    }

    func retryPatch() {
        guard let file = selectedFile else { return }
        selectFile(file)
    }

    private func classify(_ patch: GitPatch) -> GitPatchResult {
        if patch.text.utf8.count > Self.maximumPatchBytes { return .exceedsLimit }
        if patch.text.split(separator: "\n").contains(where: {
            $0.hasPrefix("Binary files ") && $0.hasSuffix(" differ")
        }) {
            return .binary
        }
        return patch.text.isEmpty ? .mergeCommit : .content(patch.text)
    }

    private func gitError(_ error: Error) -> GitError {
        error as? GitError ?? .parseFailed
    }
}
