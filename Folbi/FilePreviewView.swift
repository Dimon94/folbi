import PDFKit
import QuickLookUI
import SwiftUI

struct FilePreviewView: NSViewRepresentable {
    let url: URL
    let format: FilePreviewFormat

    func makeNSView(context: Context) -> NSView {
        switch format {
        case .pdf:
            guard let document = PDFDocument(url: url) else { return unavailableView() }
            let preview = PDFView()
            preview.document = document
            preview.autoScales = true
            return preview
        case .office:
            guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return unavailableView() }
            preview.autostarts = true
            preview.previewItem = url as NSURL
            return preview
        }
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }

    private func unavailableView() -> NSView {
        NSHostingView(rootView: VStack(spacing: 12) {
            Text("无法预览“\(url.lastPathComponent)”")
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity))
    }
}
