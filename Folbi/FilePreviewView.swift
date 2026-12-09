import AppKit
import PDFKit
import QuickLookUI
import SwiftUI

struct FilePreviewView: NSViewRepresentable {
    let url: URL
    let format: FilePreviewFormat
    let brandSkinEnabled: Bool

    final class Coordinator {
        var defaultPDFBackgroundColor: NSColor?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        switch format {
        case .pdf:
            guard let document = PDFDocument(url: url) else { return unavailableView() }
            let preview = PDFView()
            context.coordinator.defaultPDFBackgroundColor = preview.backgroundColor
            preview.document = document
            preview.autoScales = true
            preview.backgroundColor = Self.pdfBackgroundColor(
                brandSkinEnabled: brandSkinEnabled,
                defaultColor: context.coordinator.defaultPDFBackgroundColor
            )
            return preview
        case .office:
            guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return unavailableView() }
            preview.autostarts = true
            preview.previewItem = url as NSURL
            return preview
        }
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let preview = view as? PDFView {
            preview.backgroundColor = Self.pdfBackgroundColor(
                brandSkinEnabled: brandSkinEnabled,
                defaultColor: context.coordinator.defaultPDFBackgroundColor
            )
        } else if let hostingView = view as? NSHostingView<FilePreviewUnavailableView> {
            hostingView.rootView = FilePreviewUnavailableView(
                url: url,
                brandSkinEnabled: brandSkinEnabled
            )
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        (view as? QLPreviewView)?.close()
    }

    static func pdfBackgroundColor(
        brandSkinEnabled: Bool,
        defaultColor: NSColor? = nil
    ) -> NSColor {
        brandSkinEnabled ? NSColor(BrandPalette.surface) : (defaultColor ?? .underPageBackgroundColor)
    }

    private func unavailableView() -> NSView {
        NSHostingView(
            rootView: FilePreviewUnavailableView(
                url: url,
                brandSkinEnabled: brandSkinEnabled
            )
        )
    }
}

struct FilePreviewUnavailableView: View {
    let url: URL
    let brandSkinEnabled: Bool

    var body: some View {
        VStack(spacing: 12) {
            Text("无法预览“\(url.lastPathComponent)”")
            Button("用默认应用打开") {
                NSWorkspace.shared.open(url)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(brandSkinEnabled ? BrandPalette.surface : Color.clear)
        .foregroundStyle(brandSkinEnabled ? BrandPalette.primaryText : Color.primary)
        .tint(brandSkinEnabled ? BrandPalette.primaryAction : nil)
    }
}
