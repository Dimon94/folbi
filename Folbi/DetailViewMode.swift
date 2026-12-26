import Foundation

enum DetailViewSegment: Hashable, Identifiable {
    case content
    case markdownPreview
    case gitHistory

    var id: Self { self }

    func title(documentURL: URL?) -> String {
        switch self {
        case .content:
            return documentURL != nil ? "编辑" : "文件"
        case .markdownPreview:
            return "预览"
        case .gitHistory:
            return "历史"
        }
    }

    static func available(content: WorkspaceContent?, hasGitHistory: Bool) -> [DetailViewSegment] {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        var segments: [DetailViewSegment] = [.content]
        if MarkdownPreviewability.isPreviewable(documentURL: documentURL) {
            segments.append(.markdownPreview)
        }
        if hasGitHistory {
            segments.append(.gitHistory)
        }
        return segments
    }
}

enum DetailViewMode: Equatable {
    case content
    case gitHistory(GitHistoryModel)

    static func == (lhs: DetailViewMode, rhs: DetailViewMode) -> Bool {
        switch (lhs, rhs) {
        case (.content, .content):
            return true
        case (.gitHistory(let lhsModel), .gitHistory(let rhsModel)):
            return lhsModel === rhsModel
        default:
            return false
        }
    }

    var isShowingHistory: Bool {
        if case .gitHistory = self {
            return true
        }
        return false
    }

    var historyModel: GitHistoryModel? {
        if case .gitHistory(let model) = self {
            return model
        }
        return nil
    }

    var showsDocumentToolbarItems: Bool {
        !isShowingHistory
    }

    func activeSegment(
        content: WorkspaceContent?,
        hasGitHistory: Bool,
        isPreviewingMarkdown: Bool = false
    ) -> DetailViewSegment {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        switch self {
        case .content:
            if isPreviewingMarkdown,
               MarkdownPreviewability.isPreviewable(documentURL: documentURL) {
                return .markdownPreview
            }
            return .content
        case .gitHistory:
            return hasGitHistory ? .gitHistory : .content
        }
    }

    @MainActor
    mutating func select(
        segment: DetailViewSegment,
        content: WorkspaceContent?,
        gitHistory: GitHistoryModel?,
        resignFirstResponder: () -> Void
    ) {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        switch segment {
        case .content:
            self = .content
        case .markdownPreview:
            guard MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
                return
            }
            self = .content
        case .gitHistory:
            guard let gitHistory else {
                return
            }
            if case .gitHistory(let currentHistory) = self, currentHistory === gitHistory {
                return
            }
            resignFirstResponder()
            gitHistory.enterHistory()
            self = .gitHistory(gitHistory)
        }
    }
}

struct DetailViewModeState: Equatable {
    private(set) var mode: DetailViewMode = .content

    var historyModel: GitHistoryModel? {
        guard case .gitHistory(let model) = mode else { return nil }
        return model
    }

    var isShowingHistory: Bool {
        historyModel != nil
    }

    @discardableResult
    mutating func toggleHistory(gitHistory: GitHistoryModel?) -> GitHistoryModel? {
        if isShowingHistory {
            mode = .content
            return nil
        }
        guard let gitHistory else { return nil }
        mode = .gitHistory(gitHistory)
        return gitHistory
    }

    mutating func handleContentChange(_ content: WorkspaceContent?) {
        mode = .content
    }

    mutating func handleGitHistoryChange(_ gitHistory: GitHistoryModel?) {
        if case .gitHistory(let currentHistory) = mode,
           gitHistory.map(ObjectIdentifier.init) != ObjectIdentifier(currentHistory) {
            mode = .content
        }
    }

    mutating func exitHistory() {
        if isShowingHistory {
            mode = .content
        }
    }
}
