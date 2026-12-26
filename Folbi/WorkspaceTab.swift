import Combine
import Foundation

enum WorkspacePane: Equatable, Hashable, Sendable {
    case primary
    case secondary
}

enum SplitOrientation: String, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case horizontal
    case vertical

    var id: Self { self }

    var toggled: SplitOrientation {
        self == .horizontal ? .vertical : .horizontal
    }

    var symbolName: String {
        switch self {
        case .horizontal:
            return "rectangle.split.2x1"
        case .vertical:
            return "rectangle.split.1x2"
        }
    }
}

enum WorkspaceSplitMode: Equatable, Hashable, Sendable {
    case single
    case splitTabs(secondaryTabID: UUID, orientation: SplitOrientation)
    case markdownPreview(orientation: SplitOrientation)

    var isSplit: Bool {
        if case .single = self {
            return false
        }
        return true
    }

    var secondaryTabID: UUID? {
        if case .splitTabs(let tabID, _) = self {
            return tabID
        }
        return nil
    }

    var isMarkdownPreviewSplit: Bool {
        if case .markdownPreview = self {
            return true
        }
        return false
    }
}

@MainActor
final class WorkspaceTab: ObservableObject, Identifiable {
    let id: UUID
    @Published var content: WorkspaceContent
    @Published var documentRevision = 0
    @Published private(set) var programmaticEditRevision = 0
    var documentEditorKind: DocumentEditorKind = .source
    @Published var previewRevision = 0
    @Published var isDirty = false
    @Published var externalDocumentState: ExternalDocumentState = .synced
    @Published var automaticSaveError: String?

    @UnobservedPublished var text = "" {
        didSet {
            guard !isApplyingDiskContent else { return }
            updateDirtyState()
            if !isDirty, automaticSaveError != nil {
                automaticSaveError = nil
            }
            onTextEdited?(self)
        }
    }

    func updateDirtyState() {
        let nextDirty = text.utf8.count != savedText.utf8.count || text != savedText
        if isDirty != nextDirty {
            isDirty = nextDirty
        }
    }

    var savedText = ""
    var fingerprint: FileFingerprint?
    var previewFingerprint: FileFingerprint?
    var pendingAutomaticSave: Task<Void, Never>?
    private var inFlightWriteTask: Task<Bool, Never>?
    var isApplyingDiskContent = false
    var onTextEdited: (@MainActor (WorkspaceTab) -> Void)?

    init(id: UUID = UUID(), content: WorkspaceContent) {
        self.id = id
        self.content = content
    }

    var url: URL {
        content.url
    }

    var documentURL: URL? {
        guard case .document(let url) = content else { return nil }
        return url
    }

    var previewURL: URL? {
        guard case .readOnlyPreview(let url, _) = content else { return nil }
        return url
    }

    var displayName: String {
        let name = url.lastPathComponent
        return name.isEmpty ? url.path : name
    }

    var hasUnresolvedDocumentChanges: Bool {
        isDirty
    }

    var canSave: Bool {
        documentURL != nil && (isDirty || externalDocumentState.hasIssue)
    }

    var hasActiveWrite: Bool {
        inFlightWriteTask != nil
    }

    var isMarkdownPreviewable: Bool {
        MarkdownPreviewability.isPreviewable(documentURL: documentURL)
    }

    func applyLoadedDocument(
        url: URL,
        text loadedText: String,
        fingerprint loadedFingerprint: FileFingerprint,
        editorKind: DocumentEditorKind
    ) {
        cancelAutomaticSave()
        documentEditorKind = editorKind
        if documentURL != url || text != loadedText || documentRevision == 0 {
            documentRevision += 1
        }
        isApplyingDiskContent = true
        text = loadedText
        isApplyingDiskContent = false
        savedText = loadedText
        content = .document(url)
        fingerprint = loadedFingerprint
        previewFingerprint = nil
        isDirty = false
        externalDocumentState = .synced
        automaticSaveError = nil
    }

    func reset(to newContent: WorkspaceContent) {
        cancelAutomaticSave()
        isApplyingDiskContent = true
        text = ""
        isApplyingDiskContent = false
        savedText = ""
        content = newContent
        fingerprint = nil
        previewFingerprint = nil
        isDirty = false
        externalDocumentState = .synced
        automaticSaveError = nil
    }

    func applyProgrammaticEdit(_ updatedText: String) {
        guard text.utf8.count != updatedText.utf8.count || text != updatedText else { return }
        programmaticEditRevision &+= 1
        text = updatedText
    }

    func waitForWrite() async {
        while let task = inFlightWriteTask {
            _ = await task.value
        }
    }

    func performWrite(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        await waitForWrite()
        cancelAutomaticSave()
        let task = Task {
            defer { inFlightWriteTask = nil }
            return await operation()
        }
        inFlightWriteTask = task
        return await task.value
    }

    func cancelAutomaticSave() {
        pendingAutomaticSave?.cancel()
        pendingAutomaticSave = nil
    }
}
