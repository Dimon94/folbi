import AppKit
import PDFKit
import QuickLookUI
import SwiftUI

struct PreviewShellView: View {
    let url: URL
    let format: FilePreviewFormat
    var revision: Int = 0
    let onReload: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 0) {
            FilePreviewView(
                url: url,
                format: format,
                revision: revision,
                onReload: onReload
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
                .overlay(surfaceTheme.divider)

            PreviewStatusBar(
                url: url,
                onReload: onReload,
                onOpenExternally: { NSWorkspace.shared.open(url) }
            )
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
    @Environment(\.surfaceTheme) private var surfaceTheme
    var onReload: (() -> Void)? = nil

    @State private var content: Content = .loading
    @State private var loadedPath: String?
    @State private var localReloadCount = 0
    @State private var password = ""
    @State private var unlockError: String?

    var body: some View {
        let effectiveRevision = revision + localReloadCount
        view(for: content)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceTheme.primarySurface)
            .task(id: TaskKey(path: url.path, format: format, revision: effectiveRevision)) {
                password = ""
                unlockError = nil
                let targetPath = url.path
                let isReloadingReadySameFile: Bool
                if loadedPath == targetPath {
                    switch content {
                    case .pdf, .office:
                        isReloadingReadySameFile = true
                    case .loading, .lockedPDF, .missingFile, .unreadableFile:
                        isReloadingReadySameFile = false
                    }
                } else {
                    isReloadingReadySameFile = false
                }
                if !isReloadingReadySameFile {
                    content = .loading
                }
                if let loaded = await Self.loadAsync(
                    url: url,
                    format: format,
                    revision: effectiveRevision
                ) {
                    content = loaded
                    loadedPath = targetPath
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

    @ViewBuilder
    private func view(for content: Content) -> some View {
        switch content {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在载入预览…")
                    .font(.callout)
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .pdf(let document):
            PDFDocumentView(document: document, backgroundColor: Self.pdfBackgroundColor(surfaceTheme: surfaceTheme))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .office(let previewURL, let previewRevision):
            QuickLookPreviewView(url: previewURL, revision: previewRevision)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .lockedPDF(let document):
            PDFUnlockCardView(
                fileName: url.lastPathComponent,
                password: $password,
                errorMessage: unlockError,
                surfaceTheme: surfaceTheme,
                onUnlock: { attemptUnlock(document) },
                onOpenExternally: { NSWorkspace.shared.open(url) }
            )
        case .missingFile:
            fallbackView(
                systemImage: "doc.questionmark",
                title: "文件已不存在",
                message: "“\(url.lastPathComponent)”可能已被移动或删除。",
                showsFinderAction: false
            )
        case .unreadableFile(let reason):
            fallbackView(
                systemImage: "exclamationmark.triangle",
                title: "无法预览“\(url.lastPathComponent)”",
                message: reason,
                showsFinderAction: true
            )
        }
    }

    private func fallbackView(
        systemImage: String,
        title: String,
        message: String,
        showsFinderAction: Bool
    ) -> some View {
        VStack(spacing: 0) {
            Image(systemName: systemImage)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(surfaceTheme.secondaryText)
                .accessibilityHidden(true)
                .padding(.bottom, 16)
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(surfaceTheme.primaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)
            Text(message)
                .font(.body)
                .foregroundStyle(surfaceTheme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 20)
            HStack(spacing: 10) {
                if showsFinderAction {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("重新载入") {
                    triggerReload()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: 420)
        .padding(32)
    }

    static func pdfBackgroundColor(surfaceTheme: SurfaceTheme) -> NSColor {
        surfaceTheme.isBrandSkin ? NSColor(surfaceTheme.primarySurface) : .underPageBackgroundColor
    }

    private func attemptUnlock(_ document: PDFDocument) {
        if Self.unlockPDF(document, password: password) {
            password = ""
            unlockError = nil
            content = .pdf(document)
        } else {
            unlockError = "密码不正确，请重试。"
        }
    }

    private func triggerReload() {
        if let onReload {
            onReload()
        } else {
            localReloadCount += 1
        }
    }

    enum Content: @unchecked Sendable {
        case loading
        case pdf(PDFDocument)
        case office(URL, revision: Int)
        case lockedPDF(PDFDocument)
        case missingFile
        case unreadableFile(String)
    }

    nonisolated static func unlockPDF(_ document: PDFDocument, password: String) -> Bool {
        document.unlock(withPassword: password) && !document.isLocked
    }

    nonisolated static func loadAsync(
        url: URL,
        format: FilePreviewFormat,
        revision: Int = 0,
        loader: @escaping @Sendable (URL, FilePreviewFormat, Int) -> Content = {
            FilePreviewView.load(url: $0, format: $1, revision: $2)
        }
    ) async -> Content? {
        guard !Task.isCancelled else { return nil }
        let loadTask = Task.detached(priority: .userInitiated) {
            loader(url, format, revision)
        }
        let result = await withTaskCancellationHandler {
            await loadTask.value
        } onCancel: {
            loadTask.cancel()
        }
        guard !Task.isCancelled else { return nil }
        return result
    }

    nonisolated static func load(url: URL, format: FilePreviewFormat, revision: Int = 0) -> Content {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            return .missingFile
        }
        let resolvedURL = url.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isReadableKey, .fileSizeKey]),
              values.isSymbolicLink != true, values.isRegularFile == true else {
            return .unreadableFile("该路径不是可预览的普通文件。")
        }
        guard values.isReadable == true, fileManager.isReadableFile(atPath: resolvedURL.path) else {
            return .unreadableFile("没有读取该文件的权限。")
        }
        guard (values.fileSize ?? 0) > 0 else {
            return .unreadableFile("文件内容为空，无法预览。")
        }

        switch format {
        case .pdf:
            guard let document = PDFDocument(url: url) else {
                return .unreadableFile("PDF 文件已损坏或格式无效，无法预览。")
            }
            if document.isLocked {
                return .lockedPDF(document)
            }
            return .pdf(document)
        case .office:
            guard hasValidOfficeHeader(at: resolvedURL) else {
                return .unreadableFile("文件已损坏或不是有效的 Office 文档，无法预览。")
            }
            return .office(url, revision: revision)
        }
    }

    nonisolated static func hasValidOfficeHeader(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count >= 4 else { return false }
        let bytes = [UInt8](header)
        let isZip = bytes[0] == 0x50
            && bytes[1] == 0x4B
            && ((bytes[2] == 0x03 && bytes[3] == 0x04)
                || (bytes[2] == 0x05 && bytes[3] == 0x06)
                || (bytes[2] == 0x07 && bytes[3] == 0x08))
        let ole2Magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        let isOLE2 = bytes.count >= 8 && Array(bytes.prefix(8)) == ole2Magic
        return isZip || isOLE2
    }

    private struct TaskKey: Equatable {
        let path: String
        let format: FilePreviewFormat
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

private struct PDFDocumentView: NSViewRepresentable {
    let document: PDFDocument
    let backgroundColor: NSColor

    func makeNSView(context: Context) -> PDFView {
        let preview = PDFView()
        preview.autoScales = true
        preview.document = document
        preview.backgroundColor = backgroundColor
        return preview
    }

    func updateNSView(_ view: PDFView, context: Context) {
        view.backgroundColor = backgroundColor
        if view.document !== document {
            view.document = document
        }
    }
}

private struct QuickLookPreviewView: NSViewRepresentable {
    let url: URL
    let revision: Int
    @Environment(\.surfaceTheme) private var surfaceTheme

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            return NSHostingView(rootView: FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme))
        }
        preview.autostarts = true
        preview.previewItem = url as NSURL
        context.coordinator.lastURL = url
        context.coordinator.lastRevision = revision
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let fallback = view as? NSHostingView<FilePreviewUnavailableView> {
            fallback.rootView = FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme)
            return
        }
        guard let preview = view as? QLPreviewView else { return }
        let urlChanged = context.coordinator.lastURL != url
        let revisionChanged = context.coordinator.lastRevision != revision
        guard urlChanged || revisionChanged else { return }
        context.coordinator.lastURL = url
        context.coordinator.lastRevision = revision
        if urlChanged {
            preview.previewItem = url as NSURL
        } else {
            preview.refreshPreviewItem()
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        (view as? QLPreviewView)?.close()
    }

    final class Coordinator {
        var lastURL: URL?
        var lastRevision: Int?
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
