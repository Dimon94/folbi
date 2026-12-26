import AppKit
import SwiftUI

struct PlainTextEditor: NSViewRepresentable {
    let text: String
    let font: NSFont
    let textColor: NSColor
    let backgroundColor: NSColor
    let insertionPointColor: NSColor
    let isEditable: Bool
    let navigationTarget: EditorNavigationTarget?
    let onConsumeNavigation: (UUID) -> Void
    let onFocus: () -> Void
    let onEdit: (String) -> Void

    init(
        text: String,
        font: NSFont,
        textColor: NSColor,
        backgroundColor: NSColor,
        insertionPointColor: NSColor,
        isEditable: Bool,
        navigationTarget: EditorNavigationTarget? = nil,
        onConsumeNavigation: @escaping (UUID) -> Void = { _ in },
        onFocus: @escaping () -> Void = {},
        onEdit: @escaping (String) -> Void
    ) {
        self.text = text
        self.font = font
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.insertionPointColor = insertionPointColor
        self.isEditable = isEditable
        self.navigationTarget = navigationTarget
        self.onConsumeNavigation = onConsumeNavigation
        self.onFocus = onFocus
        self.onEdit = onEdit
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true

        let editor = PlainTextView(usingTextLayoutManager: false)
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.textContainer?.size = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineBreakMode = .byCharWrapping
        editor.isRichText = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainerInset = NSSize(width: 8, height: 4)
        editor.font = font
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.delegate = context.coordinator
        context.coordinator.onFocus = onFocus
        editor.onFocus = { [weak coordinator = context.coordinator] in
            coordinator?.onFocus?()
        }
        scrollView.documentView = editor
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let editor = scrollView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.onFocus = onFocus
        coordinator.onEdit = onEdit
        editor.isEditable = isEditable
        editor.backgroundColor = backgroundColor
        editor.insertionPointColor = insertionPointColor
        if editor.textColor != textColor {
            editor.textColor = textColor
        }
        if coordinator.displayedText != text {
            coordinator.displayedText = text
            editor.string = text
        }
        if let target = navigationTarget, coordinator.lastAppliedNavigationID != target.id {
            coordinator.lastAppliedNavigationID = target.id
            let range = target.utf16Range(in: editor.string)
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            let consume = onConsumeNavigation
            DispatchQueue.main.async {
                consume(target.id)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var displayedText = ""
        var lastAppliedNavigationID: UUID?
        var onFocus: (() -> Void)?
        var onEdit: ((String) -> Void)?

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            let text = editor.string
            displayedText = text
            onEdit?(text)
        }
    }
}

final class PlainTextView: NSTextView {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            onFocus?()
        }
        return became
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        super.mouseDown(with: event)
    }

    @objc func undo(_ sender: Any?) {
        if isEditable { undoManager?.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if isEditable { undoManager?.redo() }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            return isEditable && undoManager?.canUndo == true
        case #selector(redo(_:)):
            return isEditable && undoManager?.canRedo == true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
}
