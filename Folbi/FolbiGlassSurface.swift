import AppKit
import SwiftUI

struct FolbiGlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.surfaceTheme) private var surfaceTheme

    func body(content: Content) -> some View {
        if !surfaceTheme.usesLiquidGlass {
            content
                .background {
                    shape.fill(surfaceTheme.floatingSurface)
                }
                .overlay {
                    shape.strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
                }
                .shadow(
                    color: Color.black.opacity(surfaceTheme.isBrandSkin ? 0.08 : 0.14),
                    radius: 10,
                    x: 0,
                    y: 4
                )
        } else if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content
                    .glassEffect(.regular, in: shape)
            }
            .overlay {
                if surfaceTheme.isHighContrast {
                    shape.strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
                }
            }
        } else {
            content
                .background {
                    VisualEffectGlassBackdrop()
                        .clipShape(shape)
                }
                .overlay {
                    shape.strokeBorder(surfaceTheme.chromeBorder, lineWidth: 1)
                }
                .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 4)
        }
    }
}

struct FolbiTabStripSurface: ViewModifier {
    @Environment(\.surfaceTheme) private var surfaceTheme

    func body(content: Content) -> some View {
        if !surfaceTheme.usesLiquidGlass {
            content
                .background(surfaceTheme.tabStripSurface)
        } else if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content
                    .glassEffect(.regular, in: Rectangle())
            }
        } else {
            content
                .background {
                    VisualEffectGlassBackdrop(material: .headerView)
                }
        }
    }
}

extension View {
    func folbiGlassSurface<S: InsettableShape>(in shape: S) -> some View {
        modifier(FolbiGlassSurface(shape: shape))
    }

    func folbiTabStripSurface() -> some View {
        modifier(FolbiTabStripSurface())
    }
}

private struct VisualEffectGlassBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .withinWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = .withinWindow
        nsView.state = .active
    }
}
