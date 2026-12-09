import AppKit
import PDFKit
import QuickLookUI
import SwiftUI

struct FilePreviewView: NSViewRepresentable {
    let url: URL
    let format: FilePreviewFormat
    @Environment(\.surfaceTheme) private var surfaceTheme

    func makeNSView(context: Context) -> NSView {
        switch format {
        case .pdf:
            guard let document = PDFDocument(url: url) else { return unavailableView() }
            let preview = PDFView()
            preview.document = document
            preview.autoScales = true
            preview.backgroundColor = Self.pdfBackgroundColor(surfaceTheme: surfaceTheme)
            return preview
        case .office:
            guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return unavailableView() }
            preview.autostarts = true
            preview.previewItem = url as NSURL
            return preview
        }
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let pdfView = view as? PDFView {
            pdfView.backgroundColor = Self.pdfBackgroundColor(surfaceTheme: surfaceTheme)
        } else if let hostingView = view as? NSHostingView<FilePreviewUnavailableView> {
            hostingView.rootView = FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme)
        }
    }

    static func pdfBackgroundColor(surfaceTheme: SurfaceTheme) -> NSColor {
        surfaceTheme.isBrandSkin ? NSColor(surfaceTheme.primarySurface) : .underPageBackgroundColor
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }

    private func unavailableView() -> NSView {
        NSHostingView(rootView: FilePreviewUnavailableView(url: url, surfaceTheme: surfaceTheme))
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
