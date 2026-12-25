import SwiftUI

struct InlineActionButton: View {
    enum Style {
        case primary
        case secondary
    }

    let title: String
    let style: Style
    let accessibilityLabelText: String?
    let accessibilityHintText: String?
    let action: () -> Void
    @Environment(\.surfaceTheme) private var surfaceTheme

    init(
        title: String,
        style: Style,
        accessibilityLabel: String? = nil,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.style = style
        self.accessibilityLabelText = accessibilityLabel
        self.accessibilityHintText = accessibilityHint
        self.action = action
    }

    var body: some View {
        let tokens = surfaceTheme.inlineControl
        let shape = RoundedRectangle(cornerRadius: tokens.cornerRadius, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(style == .primary ? tokens.primaryForeground : tokens.secondaryForeground)
                .background(shape.fill(style == .primary ? tokens.primaryBackground : tokens.secondaryBackground))
                .overlay(shape.strokeBorder(tokens.border, lineWidth: style == .secondary ? 1 : 0))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabelText ?? title)
        .accessibilityHint(accessibilityHintText ?? "")
    }
}

struct InlineCopyButton: View {
    let value: String
    let title: String?
    let copiedTitle: String
    let helpText: String
    let accessibilityLabelText: String?
    let onCopy: (String) -> Void

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?

    init(
        value: String,
        title: String? = nil,
        copiedTitle: String = "已复制",
        helpText: String,
        accessibilityLabel: String? = nil,
        onCopy: @escaping (String) -> Void
    ) {
        self.value = value
        self.title = title
        self.copiedTitle = copiedTitle
        self.helpText = helpText
        self.accessibilityLabelText = accessibilityLabel
        self.onCopy = onCopy
    }

    var body: some View {
        let tokens = surfaceTheme.inlineControl
        let shape = RoundedRectangle(cornerRadius: tokens.cornerRadius, style: .continuous)
        Button {
            onCopy(value)
            isCopied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                isCopied = false
            }
        } label: {
            labelContent
                .foregroundStyle(isCopied ? tokens.copiedForeground : tokens.secondaryForeground)
                .background(shape.fill(tokens.secondaryBackground))
                .overlay(shape.strokeBorder(tokens.border, lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(resolvedAccessibilityLabel)
        .onChange(of: value) { _ in
            resetTask?.cancel()
            isCopied = false
        }
        .onDisappear {
            resetTask?.cancel()
        }
    }

    @ViewBuilder
    private var labelContent: some View {
        if let title {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                Text(isCopied ? copiedTitle : title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
        } else {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
        }
    }

    private var resolvedAccessibilityLabel: String {
        if let accessibilityLabelText {
            return accessibilityLabelText
        }
        if let title {
            return isCopied ? copiedTitle : title
        }
        return helpText
    }
}
