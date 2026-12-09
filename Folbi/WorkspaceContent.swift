import Foundation

enum WorkspaceContent: Equatable {
    case document(URL)
    case image(URL)
    case readOnlyPreview(URL, FilePreviewFormat)
    case unsupportedFile(URL, reason: String)

    init(fileURL: URL) {
        switch ImageOpenPolicy.evaluate(fileURL) {
        case .displayable, .exceedsPixelLimit:
            self = .image(fileURL)
        case .notImage:
            if let format = FilePreviewFormat(pathExtension: fileURL.pathExtension) {
                self = .readOnlyPreview(fileURL, format)
            } else {
                self = .document(fileURL)
            }
        }
    }

    var url: URL {
        switch self {
        case .document(let url), .image(let url), .readOnlyPreview(let url, _), .unsupportedFile(let url, _):
            return url
        }
    }
}

enum FilePreviewFormat: Equatable {
    case pdf
    case office

    init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "pdf":
            self = .pdf
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx":
            self = .office
        default:
            return nil
        }
    }
}
