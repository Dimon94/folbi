import SwiftUI

struct TabStripOverflowState: Equatable {
    let hasLeadingOverflow: Bool
    let hasTrailingOverflow: Bool

    static let none = TabStripOverflowState(hasLeadingOverflow: false, hasTrailingOverflow: false)

    static func resolve(
        contentMinX: CGFloat,
        contentMaxX: CGFloat,
        viewportWidth: CGFloat,
        tolerance: CGFloat = 1
    ) -> TabStripOverflowState {
        guard viewportWidth > 0 else {
            return .none
        }
        return TabStripOverflowState(
            hasLeadingOverflow: contentMinX < -tolerance,
            hasTrailingOverflow: contentMaxX > viewportWidth + tolerance
        )
    }
}

private struct TabStripContentFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

private struct TabStripViewportWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct EditorTabStripView: View {
    @ObservedObject var model: WorkspaceModel
    var isPreviewing: Bool = false
    let onSelectTab: (UUID) -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var contentFrame: CGRect = .zero
    @State private var viewportWidth: CGFloat = 0
    @State private var isTabSwitcherPresented = false
    @State private var isSwitcherHovering = false

    private let scrollSpaceName = "editorTabStripScroll"

    static func isTabSplitVisible(
        tabID: UUID,
        activeTabID: UUID?,
        visibleTabIDs: Set<UUID>,
        isPreviewing: Bool
    ) -> Bool {
        !isPreviewing && visibleTabIDs.contains(tabID) && activeTabID != tabID
    }

    static func closeButtonHelpText(isActive: Bool) -> String {
        isActive ? "关闭标签页（⌘W）" : "关闭标签页"
    }

    static func tabAccessibilityValue(isActive: Bool, isSplitVisible: Bool) -> String {
        if isActive {
            return "当前标签页"
        }
        if isSplitVisible {
            return "分栏可见"
        }
        return ""
    }

    static func tabAccessibilityHint(isActive: Bool, isSplitVisible: Bool) -> String {
        if isSplitVisible {
            return "当前已在分栏中显示，点按以切换焦点"
        }
        if !isActive {
            return "点按以切换到此标签页"
        }
        return ""
    }

    private var overflowState: TabStripOverflowState {
        TabStripOverflowState.resolve(
            contentMinX: contentFrame.minX,
            contentMaxX: contentFrame.maxX,
            viewportWidth: viewportWidth
        )
    }

    var body: some View {
        let visibleTabIDs = model.visibleTabIDs
        let activeTabID = model.activeTabID

        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(model.tabs) { tab in
                                let isActive = activeTabID == tab.id
                                let isSplitVisible = Self.isTabSplitVisible(
                                    tabID: tab.id,
                                    activeTabID: activeTabID,
                                    visibleTabIDs: visibleTabIDs,
                                    isPreviewing: isPreviewing
                                )
                                EditorTabItemView(
                                    tab: tab,
                                    isActive: isActive,
                                    isSplitVisible: isSplitVisible,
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
                        .background(
                            GeometryReader { contentGeometry in
                                Color.clear.preference(
                                    key: TabStripContentFramePreferenceKey.self,
                                    value: contentGeometry.frame(in: .named(scrollSpaceName))
                                )
                            }
                        )
                    }
                    .coordinateSpace(name: scrollSpaceName)
                    .background(
                        GeometryReader { viewportGeometry in
                            Color.clear.preference(
                                key: TabStripViewportWidthPreferenceKey.self,
                                value: viewportGeometry.size.width
                            )
                        }
                    )
                    .onPreferenceChange(TabStripContentFramePreferenceKey.self) { frame in
                        if abs(frame.minX - contentFrame.minX) > 0.5 || abs(frame.maxX - contentFrame.maxX) > 0.5 {
                            contentFrame = frame
                        }
                    }
                    .onPreferenceChange(TabStripViewportWidthPreferenceKey.self) { width in
                        if abs(width - viewportWidth) > 0.5 {
                            viewportWidth = width
                        }
                    }
                    .mask {
                        HStack(spacing: 0) {
                            if overflowState.hasLeadingOverflow {
                                LinearGradient(
                                    colors: [.clear, .black],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 20)
                            }
                            Color.black
                            if overflowState.hasTrailingOverflow {
                                LinearGradient(
                                    colors: [.black, .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 24)
                            }
                        }
                    }
                    .onChange(of: model.activeTabID) { newID in
                        guard let newID else { return }
                        proxy.scrollTo(newID)
                    }
                }

                Rectangle()
                    .fill(surfaceTheme.divider)
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 4)

                Button {
                    isTabSwitcherPresented.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isTabSwitcherPresented ? surfaceTheme.primaryText : surfaceTheme.secondaryText)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(
                                    isTabSwitcherPresented
                                        ? surfaceTheme.primaryText.opacity(0.1)
                                        : (isSwitcherHovering ? surfaceTheme.primaryText.opacity(0.06) : Color.clear)
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 5)
                .onHover { hovering in
                    isSwitcherHovering = hovering
                }
                .help("全部已打开标签页")
                .accessibilityLabel("切换已打开标签页")
                .accessibilityValue("\(model.tabs.count) 个标签页")
                .popover(isPresented: $isTabSwitcherPresented, arrowEdge: .bottom) {
                    EditorTabSwitcherPopoverView(
                        tabs: model.tabs,
                        activeTabID: activeTabID,
                        visibleTabIDs: visibleTabIDs,
                        isPreviewing: isPreviewing
                    ) { tabID in
                        isTabSwitcherPresented = false
                        onSelectTab(tabID)
                    }
                    .environment(\.surfaceTheme, surfaceTheme)
                }
            }
            .frame(height: 30)
            .folbiTabStripSurface()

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
    let isSplitVisible: Bool
    let canCloseOthers: Bool
    let onSelect: () -> Void
    let onOpenInSplit: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovering = false

    var body: some View {
        let showsCloseButton = isHovering || isActive

        HStack(spacing: 5) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Image(systemName: FileTreeIcon.symbolName(for: tab.url, isDirectory: false))
                        .font(.system(size: 11))
                        .foregroundStyle(iconColor)
                        .accessibilityHidden(true)

                    Text(tab.displayName)
                        .font(.system(size: 12, weight: isActive ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(titleColor)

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
            .accessibilityAddTraits(isActive ? .isSelected : [])
            .accessibilityValue(EditorTabStripView.tabAccessibilityValue(isActive: isActive, isSplitVisible: isSplitVisible))
            .accessibilityHint(EditorTabStripView.tabAccessibilityHint(isActive: isActive, isSplitVisible: isSplitVisible))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(surfaceTheme.secondaryText)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(showsCloseButton ? 1 : 0)
            .allowsHitTesting(showsCloseButton)
            .help(EditorTabStripView.closeButtonHelpText(isActive: isActive))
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
                .strokeBorder(borderColor, lineWidth: isActive || isSplitVisible ? 1 : 0)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(tab.url.path)
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button("在分栏中打开", action: onOpenInSplit)
            Divider()
            Button("关闭标签页", action: onClose)
            Button("关闭其他标签页", action: onCloseOthers)
                .disabled(!canCloseOthers)
        }
    }

    private var iconColor: Color {
        if isActive {
            return surfaceTheme.primaryText
        }
        if isSplitVisible {
            return surfaceTheme.accent
        }
        return surfaceTheme.secondaryText
    }

    private var titleColor: Color {
        if isActive || isSplitVisible {
            return surfaceTheme.primaryText
        }
        return surfaceTheme.secondaryText
    }

    private var backgroundColor: Color {
        if isActive {
            return surfaceTheme.activeTabSurface
        }
        if isHovering {
            return surfaceTheme.primaryText.opacity(0.06)
        }
        if isSplitVisible {
            return surfaceTheme.accent.opacity(0.06)
        }
        return Color.clear
    }

    private var borderColor: Color {
        if isActive {
            return surfaceTheme.chromeBorder
        }
        if isSplitVisible {
            return surfaceTheme.accent.opacity(surfaceTheme.isHighContrast ? 0.9 : 0.65)
        }
        return Color.clear
    }
}

private struct EditorTabSwitcherPopoverView: View {
    let tabs: [WorkspaceTab]
    let activeTabID: UUID?
    let visibleTabIDs: Set<UUID>
    let isPreviewing: Bool
    let onSelectTab: (UUID) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已打开标签页（\(tabs.count)）")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(surfaceTheme.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()
                .overlay(surfaceTheme.divider)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(tabs) { tab in
                        let isActive = activeTabID == tab.id
                        let isSplitVisible = EditorTabStripView.isTabSplitVisible(
                            tabID: tab.id,
                            activeTabID: activeTabID,
                            visibleTabIDs: visibleTabIDs,
                            isPreviewing: isPreviewing
                        )
                        EditorTabSwitcherRowView(
                            tab: tab,
                            isActive: isActive,
                            isSplitVisible: isSplitVisible
                        ) {
                            onSelectTab(tab.id)
                        }
                    }
                }
                .padding(4)
            }
            .frame(height: min(CGFloat(max(tabs.count, 1)) * 28 + 8, 320))
        }
        .frame(width: 240)
        .background(surfaceTheme.isBrandSkin ? surfaceTheme.floatingSurface : Color.clear)
        .foregroundStyle(surfaceTheme.primaryText)
    }
}

private struct EditorTabSwitcherRowView: View {
    @ObservedObject var tab: WorkspaceTab
    let isActive: Bool
    let isSplitVisible: Bool
    let onSelect: () -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isHovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                Group {
                    if isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(surfaceTheme.accent)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)

                Image(systemName: FileTreeIcon.symbolName(for: tab.url, isDirectory: false))
                    .font(.system(size: 11))
                    .foregroundStyle(isActive || isSplitVisible ? surfaceTheme.accent : surfaceTheme.secondaryText)
                    .accessibilityHidden(true)

                Text(tab.displayName)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isActive ? surfaceTheme.accent : surfaceTheme.primaryText)

                Spacer(minLength: 4)

                if isSplitVisible {
                    Text("分栏")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(surfaceTheme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(surfaceTheme.accent.opacity(0.12))
                        )
                }

                if tab.externalDocumentState.hasIssue || tab.automaticSaveError != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("存在冲突或保存错误")
                } else if tab.isDirty {
                    Circle()
                        .fill(surfaceTheme.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("未保存")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(rowBackgroundColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(tab.url.path)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityValue(EditorTabStripView.tabAccessibilityValue(isActive: isActive, isSplitVisible: isSplitVisible))
    }

    private var rowBackgroundColor: Color {
        if isActive {
            return surfaceTheme.accent.opacity(0.12)
        }
        if isHovering {
            return surfaceTheme.primaryText.opacity(0.06)
        }
        return Color.clear
    }
}
