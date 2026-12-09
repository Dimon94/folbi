import AppKit
import PDFKit
import QuickLookUI
import SwiftUI

enum FilePreviewLoadState: @unchecked Sendable {
    case loading
    case pdfReady(PDFDocument)
    case pdfLocked(PDFDocument)
    case officeReady(URL)
    case missing(String)
    case failed(String)
}

enum FilePreviewLoader {
    private static let zipSignatures: [[UInt8]] = [
        [0x50, 0x4B, 0x03, 0x04],
        [0x50, 0x4B, 0x05, 0x06],
        [0x50, 0x4B, 0x07, 0x08]
    ]
    private static let ole2Signature: [UInt8] = [
        0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1
    ]

    nonisolated static func loadAsync(
        url: URL,
        format: FilePreviewFormat,
        loader: @escaping @Sendable (URL, FilePreviewFormat) -> FilePreviewLoadState = {
            FilePreviewLoader.load(url: $0, format: $1)
        }
    ) async -> FilePreviewLoadState? {
        guard !Task.isCancelled else { return nil }
        let loadTask = Task.detached(priority: .userInitiated) {
            loader(url, format)
        }
        let result = await withTaskCancellationHandler {
            await loadTask.value
        } onCancel: {
            loadTask.cancel()
        }
        guard !Task.isCancelled else { return nil }
        return result
    }

    nonisolated static func load(url: URL, format: FilePreviewFormat) -> FilePreviewLoadState {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .missing("“\(url.lastPathComponent)”可能已被移动或删除。")
        }

        switch format {
        case .pdf:
            return loadPDF(at: url)
        case .office:
            return validateOfficeFile(at: url)
        }
    }

    nonisolated static func unlockPDF(_ document: PDFDocument, password: String) -> Bool {
        document.unlock(withPassword: password) && !document.isLocked
    }

    nonisolated private static func loadPDF(at url: URL) -> FilePreviewLoadState {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return .failed("无法读取“\(url.lastPathComponent)”，请检查文件权限。")
        }
        guard let document = PDFDocument(url: url) else {
            return .failed("无法解析 PDF 文件“\(url.lastPathComponent)”。")
        }
        if document.isLocked {
            return .pdfLocked(document)
        }
        return .pdfReady(document)
    }

    nonisolated private static func validateOfficeFile(at url: URL) -> FilePreviewLoadState {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return .failed("无法读取“\(url.lastPathComponent)”，请检查文件权限。")
        }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize > 0 else {
            return .failed("文件“\(url.lastPathComponent)”为空或已损坏。")
        }
        guard let header = readHeaderBytes(at: url, maxCount: 8),
              hasValidOfficeHeader(header, pathExtension: url.pathExtension.lowercased()) else {
            return .failed("文件“\(url.lastPathComponent)”格式无效或已损坏。")
        }
        return .officeReady(url)
    }

    nonisolated private static func readHeaderBytes(at url: URL, maxCount: Int) -> [UInt8]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxCount), !data.isEmpty else { return nil }
        return Array(data)
    }

    nonisolated private static func hasValidOfficeHeader(_ bytes: [UInt8], pathExtension: String) -> Bool {
        let isZIP = bytes.count >= 4 && zipSignatures.contains { bytes.starts(with: $0) }
        let isOLE2 = bytes.count >= 8 && bytes.starts(with: ole2Signature)
        switch pathExtension {
        case "docx", "xlsx", "pptx":
            return isZIP || isOLE2
        case "doc", "xls", "ppt":
            return isOLE2 || isZIP
        default:
            return false
        }
    }
}

struct PreviewShellView: View {
    @ObservedObject var model: WorkspaceModel
    let url: URL
    let format: FilePreviewFormat
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 0) {
            if model.hasPreviewExternalChange {
                PreviewExternalChangeBanner(
                    surfaceTheme: surfaceTheme,
                    onReload: { model.reloadPreview() }
                )
            }

            Group {
                if model.isPreviewFileMissing {
                    PreviewFallbackView(
                        title: "文件已不存在",
                        message: "“\(url.lastPathComponent)”可能已被移动或删除。",
                        systemImage: "doc.questionmark",
                        surfaceTheme: surfaceTheme,
                        onReload: { model.reloadPreview() },
                        onOpenExternally: { NSWorkspace.shared.open(url) }
                    )
                } else {
                    FilePreviewView(
                        url: url,
                        format: format,
                        revision: model.previewRevision,
                        onReload: { model.reloadPreview() }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
                .overlay(surfaceTheme.divider)

            PreviewStatusBar(
                url: url,
                onReload: { model.reloadPreview() },
                onOpenExternally: { NSWorkspace.shared.open(url) }
            )
        }
    }
}

struct PreviewExternalChangeBanner: View {
    let surfaceTheme: SurfaceTheme
    let onReload: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.isBrandSkin ? surfaceTheme.accent : Color.orange)
                    .accessibilityHidden(true)
                Text("磁盘内容已变化")
                    .font(.caption.weight(.medium))
                Spacer()
                Button("重新载入", action: onReload)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(surfaceTheme.isBrandSkin ? surfaceTheme.selection.opacity(0.6) : Color.orange.opacity(0.12))

            Divider()
                .overlay(surfaceTheme.divider)
        }
    }
}

struct PreviewStatusBar: View {
    let url: URL
    let onReload: () -> Void
    let onOpenExternally: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        HStack(spacing: 12) {
            Text(url.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
            Spacer()
            Button("重新载入", action: onReload)
                .buttonStyle(.plain)
                .foregroundStyle(surfaceTheme.secondaryText)
                .help("重新载入当前预览")
            Button("用默认应用打开", action: onOpenExternally)
                .buttonStyle(.plain)
                .foregroundStyle(surfaceTheme.secondaryText)
                .help("在默认应用中打开此文件")
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}

struct FilePreviewView: View {
    let url: URL
    let format: FilePreviewFormat
    var revision: Int = 0
    var onReload: (() -> Void)? = nil

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var loadState: FilePreviewLoadState = .loading
    @State private var password = ""
    @State private var unlockError: String?

    static func pdfBackgroundColor(surfaceTheme: SurfaceTheme) -> NSColor {
        surfaceTheme.isBrandSkin ? NSColor(surfaceTheme.primarySurface) : .underPageBackgroundColor
    }

    var body: some View {
        Group {
            switch loadState {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在载入预览…")
                        .font(.caption)
                        .foregroundStyle(surfaceTheme.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .pdfReady(let document):
                PDFDocumentCanvasView(document: document, surfaceTheme: surfaceTheme)

            case .pdfLocked(let document):
                PDFUnlockCardView(
                    fileName: url.lastPathComponent,
                    password: $password,
                    errorMessage: unlockError,
                    surfaceTheme: surfaceTheme,
                    onUnlock: { attemptUnlock(document) },
                    onOpenExternally: { NSWorkspace.shared.open(url) }
                )

            case .officeReady(let officeURL):
                QuickLookPreviewCanvasView(url: officeURL, surfaceTheme: surfaceTheme)
                    .id(PreviewLoadKey(url: officeURL, revision: revision))

            case .missing(let message):
                PreviewFallbackView(
                    title: "文件已不存在",
                    message: message,
                    systemImage: "doc.questionmark",
                    surfaceTheme: surfaceTheme,
                    onReload: { onReload?() },
                    onOpenExternally: { NSWorkspace.shared.open(url) }
                )

            case .failed(let message):
                PreviewFallbackView(
                    title: "无法预览“\(url.lastPathComponent)”",
                    message: message,
                    systemImage: "exclamationmark.triangle",
                    surfaceTheme: surfaceTheme,
                    onReload: { onReload?() },
                    onOpenExternally: { NSWorkspace.shared.open(url) }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: PreviewLoadKey(url: url, revision: revision)) {
            password = ""
            unlockError = nil
            loadState = .loading
            if let result = await FilePreviewLoader.loadAsync(url: url, format: format) {
                loadState = result
            }
        }
        .onChange(of: url) { _ in
            password = ""
            unlockError = nil
        }
        .onDisappear {
            password = ""
            unlockError = nil
        }
    }

    private func attemptUnlock(_ document: PDFDocument) {
        if FilePreviewLoader.unlockPDF(document, password: password) {
            password = ""
            unlockError = nil
            loadState = .pdfReady(document)
        } else {
            unlockError = "密码不正确，请重试。"
        }
    }

    private struct PreviewLoadKey: Hashable {
        let url: URL
        let revision: Int
    }
}

private struct PDFUnlockCardView: View {
    let fileName: String
    @Binding var password: String
    let errorMessage: String?
    let surfaceTheme: SurfaceTheme
    let onUnlock: () -> Void
    let onOpenExternally: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(surfaceTheme.layeredSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(surfaceTheme.divider, lineWidth: 1)
                    )
                Image(systemName: "lock")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(surfaceTheme.isBrandSkin ? surfaceTheme.accent : surfaceTheme.secondaryText)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            .padding(.bottom, 16)

            Text("此 PDF 已加密")
                .font(.headline)
                .padding(.bottom, 6)

            Text("输入密码以解锁“\(fileName)”")
                .font(.subheadline)
                .foregroundStyle(surfaceTheme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 20)

            VStack(spacing: 10) {
                SecureField("输入文档密码", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(onUnlock)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button(action: onUnlock) {
                    Text("解锁")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            Button("用默认应用打开", action: onOpenExternally)
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(surfaceTheme.accent)
                .padding(.top, 16)
        }
        .padding(28)
        .frame(maxWidth: 360)
        .background(surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : surfaceTheme.layeredSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(surfaceTheme.divider, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(24)
    }
}

private struct PreviewFallbackView: View {
    let title: String
    let message: String
    let systemImage: String
    let surfaceTheme: SurfaceTheme
    let onReload: () -> Void
    let onOpenExternally: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(surfaceTheme.secondaryText)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(surfaceTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                Button("重新载入", action: onReload)
                    .buttonStyle(.borderedProminent)
                Button("用默认应用打开", action: onOpenExternally)
                    .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PDFDocumentCanvasView: NSViewRepresentable {
    let document: PDFDocument
    let surfaceTheme: SurfaceTheme

    func makeNSView(context: Context) -> PDFView {
        let preview = PDFView()
        preview.document = document
        preview.autoScales = true
        preview.backgroundColor = FilePreviewView.pdfBackgroundColor(surfaceTheme: surfaceTheme)
        return preview
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document {
            view.document = document
        }
        view.backgroundColor = FilePreviewView.pdfBackgroundColor(surfaceTheme: surfaceTheme)
    }
}

private struct QuickLookPreviewCanvasView: NSViewRepresentable {
    let url: URL
    let surfaceTheme: SurfaceTheme

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            return NSHostingView(rootView: FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme))
        }
        preview.autostarts = true
        preview.previewItem = url as NSURL
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let preview = view as? QLPreviewView {
            if preview.previewItem?.previewItemURL?.standardizedFileURL != url.standardizedFileURL {
                preview.previewItem = url as NSURL
            }
        } else if let hostingView = view as? NSHostingView<FilePreviewUnavailableView> {
            hostingView.rootView = FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }
}

struct FilePreviewUnavailableView: View {
    let url: URL
    let surfaceTheme: SurfaceTheme

    var body: some View {
        VStack(spacing: 12) {
            Text("无法预览“\(url.lastPathComponent)”")
                .foregroundStyle(surfaceTheme.primaryText)
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .tint(surfaceTheme.isBrandSkin ? surfaceTheme.accent : nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceTheme.primarySurface)
    }
}
