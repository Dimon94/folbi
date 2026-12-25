import AppKit
import SwiftUI

struct IncrementalLineIndex: Equatable, Sendable {
    private var lineStarts: [Int] = [0]
    private var scannedUTF16Offset = 0

    mutating func reset() {
        lineStarts = [0]
        scannedUTF16Offset = 0
    }

    mutating func invalidate(fromUTF16Offset offset: Int) {
        let clampedOffset = max(0, offset)
        let lineIndex = lineIndexForOffset(clampedOffset)
        if lineIndex + 1 < lineStarts.count {
            lineStarts.removeSubrange((lineIndex + 1)..<lineStarts.count)
        }
        scannedUTF16Offset = min(scannedUTF16Offset, lineStarts[lineIndex])
    }

    mutating func lineAndColumn(forUTF16Offset offset: Int, in text: NSString) -> (line: Int, column: Int) {
        let totalLength = text.length
        let clampedOffset = min(max(0, offset), totalLength)
        ensureIndexed(upTo: clampedOffset, in: text)
        let index = lineIndexForOffset(clampedOffset)
        let lineStart = lineStarts[index]
        return (line: index + 1, column: clampedOffset - lineStart + 1)
    }

    private mutating func ensureIndexed(upTo targetOffset: Int, in text: NSString) {
        let totalLength = text.length
        let limit = min(targetOffset, totalLength)
        while scannedUTF16Offset < limit {
            let searchRange = NSRange(location: scannedUTF16Offset, length: limit - scannedUTF16Offset)
            let newlineRange = text.rangeOfCharacter(from: .newlines, options: [], range: searchRange)
            guard newlineRange.location != NSNotFound else {
                scannedUTF16Offset = limit
                return
            }
            var nextStart = newlineRange.location + newlineRange.length
            if text.character(at: newlineRange.location) == 0x000D,
               nextStart < totalLength,
               text.character(at: nextStart) == 0x000A {
                nextStart += 1
            }
            if nextStart > lineStarts[lineStarts.count - 1] {
                lineStarts.append(nextStart)
            }
            scannedUTF16Offset = nextStart
        }
    }

    private func lineIndexForOffset(_ offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }
}

struct PlainTextEditor: NSViewRepresentable {
    let text: String
    let font: NSFont
    let textColor: NSColor
    let backgroundColor: NSColor
    let insertionPointColor: NSColor
    let isEditable: Bool
    let navigationTarget: EditorNavigationTarget?
    let onConsumeNavigation: (UUID) -> Void
    let onCursorChange: (EditorCursorState) -> Void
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
        onCursorChange: @escaping (EditorCursorState) -> Void = { _ in },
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
        self.onCursorChange = onCursorChange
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
        scrollView.documentView = editor
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let editor = scrollView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.onEdit = onEdit
        coordinator.onCursorChange = onCursorChange
        editor.isEditable = isEditable
        editor.backgroundColor = backgroundColor
        editor.insertionPointColor = insertionPointColor
        if editor.textColor != textColor {
            editor.textColor = textColor
        }
        if coordinator.displayedText != text {
            coordinator.displayedText = text
            coordinator.lineIndex.reset()
            editor.string = text
            coordinator.publishCursorState(for: editor)
        }
        if let target = navigationTarget, coordinator.lastAppliedNavigationID != target.id {
            coordinator.lastAppliedNavigationID = target.id
            let range = target.utf16Range(in: editor.string)
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            coordinator.publishCursorState(for: editor)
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
        var lineIndex = IncrementalLineIndex()
        var lastPublishedCursor: EditorCursorState?
        var onEdit: ((String) -> Void)?
        var onCursorChange: ((EditorCursorState) -> Void)?

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            lineIndex.invalidate(fromUTF16Offset: affectedCharRange.location)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            let text = editor.string
            displayedText = text
            onEdit?(text)
            publishCursorState(for: editor)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            publishCursorState(for: editor)
        }

        func publishCursorState(for editor: NSTextView) {
            let range = editor.selectedRange()
            guard range.location != NSNotFound else { return }
            let position = lineIndex.lineAndColumn(
                forUTF16Offset: range.location,
                in: editor.string as NSString
            )
            let next = EditorCursorState(
                line: position.line,
                column: position.column,
                selectionLength: range.length
            )
            guard next != lastPublishedCursor else { return }
            lastPublishedCursor = next
            let callback = onCursorChange
            DispatchQueue.main.async {
                callback?(next)
            }
        }
    }
}

private final class PlainTextView: NSTextView {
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
