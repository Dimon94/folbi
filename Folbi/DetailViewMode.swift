import Foundation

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

    func isPreviewing(documentURL: URL?) -> Bool {
        guard let documentURL, case .markdownPreview(let previewURL) = mode else {
            return false
        }
        return previewURL == documentURL
    }

    @discardableResult
    mutating func togglePreview(documentURL: URL?) -> Bool {
        guard MarkdownPreviewability.isPreviewable(documentURL: documentURL),
              let documentURL else {
            return false
        }
        if isPreviewing(documentURL: documentURL) {
            mode = .content
            return false
        }
        mode = .markdownPreview(documentURL)
        return true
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
