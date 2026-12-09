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
    private let worker: GitWorker
    private let selectionCoalescingDelay: Duration
    private var commitsGeneration: UInt64 = 0
    private var changedFilesGeneration: UInt64 = 0
    private var patchGeneration: UInt64 = 0
    private var commitsTask: Task<Void, Never>?
    private var changedFilesTask: Task<Void, Never>?
    private var patchTask: Task<Void, Never>?

    init?(
        repositoryURL: URL,
        pageSize: Int = 100,
        reader: GitRepositoryReader = GitRepositoryReader(),
        worker: GitWorker = GitWorker(),
        selectionCoalescingDelay: Duration = .milliseconds(50)
    ) {
        guard pageSize > 0 else { return nil }
        self.repositoryURL = repositoryURL.standardizedFileURL
        self.reader = reader
        self.pageSize = pageSize
        self.worker = worker
        self.selectionCoalescingDelay = selectionCoalescingDelay
    }

    convenience init?(
        rootFolderURL: URL,
        pageSize: Int = 100,
        reader: GitRepositoryReader = GitRepositoryReader(),
        worker: GitWorker = GitWorker(),
        selectionCoalescingDelay: Duration = .milliseconds(50)
    ) {
        guard pageSize > 0 else { return nil }
        guard let repositoryURL = reader.repositoryTopLevel(of: rootFolderURL) else { return nil }
        self.init(
            repositoryURL: repositoryURL,
            pageSize: pageSize,
            reader: reader,
            worker: worker,
            selectionCoalescingDelay: selectionCoalescingDelay
        )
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
        isLoadingCommits = false
        isLoadingChangedFiles = false
        isLoadingPatch = false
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
        let worker = self.worker
        isLoadingCommits = true

        commitsTask = Task { [weak self] in
            do {
                let page = try await worker.runThrowing {
                    try reader.commits(in: repositoryURL, skip: skip, maxCount: maxCount)
                }
                guard let self, !Task.isCancelled, self.commitsGeneration == generation else { return }
                self.commits.append(contentsOf: page)
                self.hasMoreCommits = page.count == maxCount
                self.commitsError = nil
                self.isLoadingCommits = false
                self.commitsTask = nil
            } catch is CancellationError {
                if let self, self.commitsGeneration == generation {
                    self.isLoadingCommits = false
                    self.commitsTask = nil
                }
            } catch {
                guard let self, !Task.isCancelled, self.commitsGeneration == generation else { return }
                self.commitsError = self.gitError(error)
                self.isLoadingCommits = false
                self.commitsTask = nil
            }
        }
    }

    /// 选择提交后按需读取变更文件；空输出按合并提交占位处理。
    func selectCommit(_ commit: GitCommit?) {
        changedFilesGeneration &+= 1
        patchGeneration &+= 1
        changedFilesTask?.cancel()
        changedFilesTask = nil
        patchTask?.cancel()
        patchTask = nil
        isLoadingPatch = false

        selectedCommit = commit
        selectedFile = nil
        guard let commit else {
            changedFiles = []
            patchResult = nil
            changedFilesError = nil
            isLoadingChangedFiles = false
            return
        }

        let generation = changedFilesGeneration
        let hash = commit.hash
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        let worker = self.worker
        let delay = self.selectionCoalescingDelay
        isLoadingChangedFiles = true

        changedFilesTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, self?.changedFilesGeneration == generation else { return }
            do {
                let files = try await worker.runThrowing {
                    try reader.changedFiles(of: hash, in: repositoryURL)
                }
                guard let self, !Task.isCancelled, self.changedFilesGeneration == generation else { return }
                self.changedFiles = files
                self.patchResult = files.isEmpty ? .mergeCommit : nil
                self.changedFilesError = nil
                self.isLoadingChangedFiles = false
                self.changedFilesTask = nil
            } catch is CancellationError {
                if let self, self.changedFilesGeneration == generation {
                    self.isLoadingChangedFiles = false
                    self.changedFilesTask = nil
                }
            } catch {
                guard let self, !Task.isCancelled, self.changedFilesGeneration == generation else { return }
                self.changedFilesError = self.gitError(error)
                self.isLoadingChangedFiles = false
                self.changedFilesTask = nil
            }
        }
    }

    /// 选择文件后只读取该文件 patch；失败时把最近的文本内容带入失败结果。
    func selectFile(_ file: GitFileChange?) {
        patchGeneration &+= 1
        patchTask?.cancel()
        patchTask = nil

        selectedFile = file
        guard let file, let commit = selectedCommit else {
            patchResult = nil
            isLoadingPatch = false
            return
        }

        let generation = patchGeneration
        let hash = commit.hash
        let path = file.path
        let repositoryURL = self.repositoryURL
        let reader = self.reader
        let worker = self.worker
        let delay = self.selectionCoalescingDelay
        let retainedContent: String? = switch patchResult {
        case .content(let text): text
        case .failure(_, let text): text
        default: nil
        }
        isLoadingPatch = true

        patchTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, self?.patchGeneration == generation else { return }
            do {
                let patch = try await worker.runThrowing {
                    try reader.patch(of: hash, path: path, in: repositoryURL)
                }
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchResult = self.classify(patch)
                self.isLoadingPatch = false
                self.patchTask = nil
            } catch GitError.exceedsLimit {
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchResult = .exceedsLimit
                self.isLoadingPatch = false
                self.patchTask = nil
            } catch is CancellationError {
                if let self, self.patchGeneration == generation {
                    self.isLoadingPatch = false
                    self.patchTask = nil
                }
            } catch {
                guard let self, !Task.isCancelled, self.patchGeneration == generation else { return }
                self.patchResult = .failure(self.gitError(error), retainedContent: retainedContent)
                self.isLoadingPatch = false
                self.patchTask = nil
            }
        }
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
