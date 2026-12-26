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
    case markdownPreview(URL)
    case gitHistory(GitHistoryModel)

    static func == (lhs: DetailViewMode, rhs: DetailViewMode) -> Bool {
        switch (lhs, rhs) {
        case (.content, .content):
            return true
        case (.markdownPreview(let lhsURL), .markdownPreview(let rhsURL)):
            return lhsURL == rhsURL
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

    func isPreviewing(documentURL: URL?) -> Bool {
        guard case .markdownPreview(let previewURL) = self,
              let documentURL else {
            return false
        }
        return previewURL == documentURL
    }

    func activeSegment(content: WorkspaceContent?, hasGitHistory: Bool) -> DetailViewSegment {
        let documentURL: URL?
        if case .document(let url) = content {
            documentURL = url
        } else {
            documentURL = nil
        }
        switch self {
        case .content:
            return .content
        case .markdownPreview(let url):
            guard url == documentURL,
                  MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
                return .content
            }
            return .markdownPreview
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
            guard let documentURL,
                  MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
                return
            }
            if case .markdownPreview(let currentURL) = self, currentURL == documentURL {
                return
            }
            resignFirstResponder()
            self = .markdownPreview(documentURL)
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

    @MainActor
    mutating func toggleMarkdownPreview(
        content: WorkspaceContent?,
        resignFirstResponder: () -> Void
    ) {
        guard case .document(let documentURL) = content,
              MarkdownPreviewability.isPreviewable(documentURL: documentURL) else {
            return
        }
        if isPreviewing(documentURL: documentURL) {
            self = .content
        } else {
            resignFirstResponder()
            self = .markdownPreview(documentURL)
        }
    }
}
