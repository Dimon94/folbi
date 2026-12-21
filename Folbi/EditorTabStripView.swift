import SwiftUI

struct EditorTabStripView: View {
    @ObservedObject var model: WorkspaceModel
    let onSelectTab: (UUID) -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(model.tabs) { tab in
                            EditorTabItemView(
                                tab: tab,
                                isActive: model.activeTabID == tab.id,
                                isSecondaryVisible: model.splitMode.secondaryTabID == tab.id && model.activeTabID != tab.id,
                                canCloseOthers: model.tabs.count > 1,
                                onSelect: { onSelectTab(tab.id) },
                                onOpenInSplit: { model.openTabInSecondaryPane(id: tab.id) },
                                onClose: {
                                    Task {
                                        _ = await model.closeTab(id: tab.id)
                                    }
                                },
                                onCloseOthers: {
                                    Task {
                                        _ = await model.closeOtherTabs(keeping: tab.id)
                                    }
                                }
                            )
                            .id(tab.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .onChange(of: model.activeTabID) { newID in
                    guard let newID else { return }
                    proxy.scrollTo(newID)
                }
            }
            .frame(height: 30)
            .background(surfaceTheme.isBrandSkin ? surfaceTheme.layeredSurface : surfaceTheme.sidebarSurface)

            Divider()
                .overlay(surfaceTheme.divider)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已打开文件标签栏")
    }
}

private struct EditorTabItemView: View {
    @ObservedObject var tab: WorkspaceTab
    let isActive: Bool
    let isSecondaryVisible: Bool
    let canCloseOthers: Bool
    let onSelect: () -> Void
    let onOpenInSplit: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Image(systemName: FileTreeIcon.symbolName(for: tab.url, isDirectory: false))
                        .font(.system(size: 11))
                        .foregroundStyle(isActive ? surfaceTheme.primaryText : surfaceTheme.secondaryText)
                        .accessibilityHidden(true)

                    Text(tab.displayName)
                        .font(.system(size: 12, weight: isActive ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(isActive ? surfaceTheme.primaryText : surfaceTheme.secondaryText)

                    if tab.externalDocumentState.hasIssue || tab.automaticSaveError != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("存在冲突或保存错误")
                    } else if tab.isDirty {
                        Circle()
                            .fill(surfaceTheme.isBrandSkin ? surfaceTheme.accent : surfaceTheme.secondaryText)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("未保存")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovering || isActive ? 1 : 0)
            .help("关闭标签页（⌘W）")
            .accessibilityLabel("关闭 \(tab.displayName)")
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(backgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isActive || isSecondaryVisible ? 1 : 0)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .help(tab.url.path)
        .contextMenu {
            Button("在分栏中打开", action: onOpenInSplit)
            Divider()
            Button("关闭标签页", action: onClose)
            Button("关闭其他标签页", action: onCloseOthers)
                .disabled(!canCloseOthers)
        }
    }

    private var backgroundColor: Color {
        if isActive {
            return surfaceTheme.isBrandSkin ? surfaceTheme.primarySurface : Color(nsColor: .controlBackgroundColor)
        }
        if isHovering {
            return surfaceTheme.primaryText.opacity(0.06)
        }
        return Color.clear
    }

    private var borderColor: Color {
        if isActive {
            return surfaceTheme.divider
        }
        if isSecondaryVisible {
            return surfaceTheme.accent.opacity(0.45)
        }
        return Color.clear
    }
}
