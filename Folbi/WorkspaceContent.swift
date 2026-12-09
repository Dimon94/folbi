import Foundation
import UniformTypeIdentifiers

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
            if let format = FilePreviewFormat(fileURL: fileURL) {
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

enum FilePreviewFormat: Equatable, Sendable {
    case pdf
    case office

    private static let officeTypes: [UTType] = [
        "com.microsoft.word.doc",
        "org.openxmlformats.wordprocessingml.document",
        "com.microsoft.excel.xls",
        "org.openxmlformats.spreadsheetml.sheet",
        "com.microsoft.powerpoint.ppt",
        "org.openxmlformats.presentationml.presentation",
    ].compactMap(UTType.init)

    init?(fileURL: URL) {
        guard fileURL.isFileURL,
              let linkValues = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              linkValues.isSymbolicLink != true,
              linkValues.isRegularFile == true
        else {
            return nil
        }

        let resolvedURL = fileURL.resolvingSymlinksInPath().standardizedFileURL
        guard let resolvedValues = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              resolvedValues.isRegularFile == true,
              let contentType = resolvedValues.contentType,
              let expectedFormat = FilePreviewFormat(pathExtension: resolvedURL.pathExtension),
              Self.matches(contentType: contentType, format: expectedFormat)
        else {
            return nil
        }

        self = expectedFormat
    }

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

    private static func matches(contentType: UTType, format: FilePreviewFormat) -> Bool {
        switch format {
        case .pdf:
            return contentType.conforms(to: .pdf)
        case .office:
            return officeTypes.contains { contentType.conforms(to: $0) }
        }
    }
}
