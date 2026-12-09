import AppKit
import SwiftUI

// COORD: repo://Folbi/InlineDiffView.swift
// POS: 历史视图模块的差异渲染单元；不读 GitHistoryModel，不写 .git 或工作区。
// TEST: repo://FolbiTests/GitHistoryViewTests.swift

/// 统一单列差异的一行：内容行各占一整行；hunk 头与「行尾无换行」标记为整宽行。
enum InlineDiffRow: Equatable, Identifiable {
    case line(id: Int, kind: Kind, oldLine: Int?, newLine: Int?, text: String)
    case hunkHeader(id: Int, text: String)
    case noNewlineMarker(id: Int)

    /// 行种类决定 gutter 哪一侧有号、符号列与底色。
    enum Kind: Equatable {
        case context
        case deleted
        case added
    }

    var id: Int {
        switch self {
        case .line(let id, _, _, _, _): id
        case .hunkHeader(let id, _): id
        case .noNewlineMarker(let id): id
        }
    }
}

/// unified patch 文本到统一单列差异行的纯解析。不启动进程，不读取文件。
enum InlineDiffParser {
    /// IN: GitPatch.text，单文件 unified patch；首个 hunk 头之前的文件头行不产生差异行。
    /// OUT: 行序列，id 从 0 递增；删除行与新增行按 patch 出现顺序各占一行，不配对；
    ///      行号自 hunk 头的 -/+ 起点逐行推进，上下文行两侧同号推进。
    /// FAIL: hunk 内无法识别的行按上下文行透传（只读查看，丢信息比误归类更糟）；
    ///      hunk 头无法解析时行号为 nil。
    /// TEST: repo://FolbiTests/GitHistoryViewTests.swift
    static func rows(from patchText: String) -> [InlineDiffRow] {
        let lines = splitLines(from: patchText)

        var rows: [InlineDiffRow] = []
        rows.reserveCapacity(lines.count)
        var oldLine: Int?
        var newLine: Int?
        var insideHunk = false

        for line in lines {
            if line.hasPrefix("@@") {
                rows.append(.hunkHeader(id: rows.count, text: String(line)))
                (oldLine, newLine) = hunkStartLines(of: line)
                insideHunk = true
                continue
            }
            guard insideHunk else { continue }

            switch line.first {
            case "-":
                rows.append(.line(
                    id: rows.count,
                    kind: .deleted,
                    oldLine: oldLine,
                    newLine: nil,
                    text: String(line.dropFirst())
                ))
                oldLine = oldLine.map { $0 + 1 }
            case "+":
                rows.append(.line(
                    id: rows.count,
                    kind: .added,
                    oldLine: nil,
                    newLine: newLine,
                    text: String(line.dropFirst())
                ))
                newLine = newLine.map { $0 + 1 }
            case "\\":
                rows.append(.noNewlineMarker(id: rows.count))
            case " ":
                rows.append(.line(
                    id: rows.count,
                    kind: .context,
                    oldLine: oldLine,
                    newLine: newLine,
                    text: String(line.dropFirst())
                ))
                oldLine = oldLine.map { $0 + 1 }
                newLine = newLine.map { $0 + 1 }
            default:
                rows.append(.line(
                    id: rows.count,
                    kind: .context,
                    oldLine: oldLine,
                    newLine: newLine,
                    text: String(line)
                ))
                oldLine = oldLine.map { $0 + 1 }
                newLine = newLine.map { $0 + 1 }
            }
        }
        return rows
    }

    static func hunkText(forRowID rowID: Int, in patchText: String) -> String? {
        guard rowID >= 0 else { return nil }
        let lines = splitLines(from: patchText)
        guard let firstHunkIndex = lines.firstIndex(where: { $0.hasPrefix("@@") }) else {
            return nil
        }
        let targetIndex = firstHunkIndex + rowID
        guard targetIndex < lines.count else { return nil }

        var hunkStart = targetIndex
        while hunkStart > firstHunkIndex && !lines[hunkStart].hasPrefix("@@") {
            hunkStart -= 1
        }

        var hunkEnd = targetIndex + 1
        while hunkEnd < lines.count && !lines[hunkEnd].hasPrefix("@@") {
            hunkEnd += 1
        }

        return lines[hunkStart..<hunkEnd].joined(separator: "\n")
    }

    private static func splitLines(from patchText: String) -> [Substring] {
        var lines = patchText.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    /// 从 hunk 头解析两侧起始行号：「@@ -旧起点[,行数] +新起点[,行数] @@」，行数可省略。
    /// 无法解析返回双 nil，该 hunk 的行 gutter 留空。
    private static func hunkStartLines(of header: Substring) -> (old: Int?, new: Int?) {
        let fields = header.split(separator: " ")
        guard fields.count >= 3 else { return (nil, nil) }
        return (startLine(of: fields[1], prefix: "-"), startLine(of: fields[2], prefix: "+"))
    }

    private static func startLine(of field: Substring, prefix: Character) -> Int? {
        guard field.first == prefix else { return nil }
        return Int(field.dropFirst().prefix(while: { $0.isNumber }))
    }
}

struct InlineDiffView: View, Equatable {
    let patchText: String

    var body: some View {
        let rows = InlineDiffParser.rows(from: patchText)
        if rows.isEmpty {
            HistoryColumnPlaceholder(message: "无文本差异", systemImage: "doc.text")
        } else {
            InlineDiffCanvas(patchText: patchText, rows: rows)
        }
    }
}

struct InlineDiffPalette: Equatable {
    let appearanceMode: AppearanceMode
    let colorScheme: ColorScheme
    let surfaceTheme: SurfaceTheme

    init(
        appearanceMode: AppearanceMode,
        colorScheme: ColorScheme,
        surfaceTheme: SurfaceTheme? = nil
    ) {
        self.appearanceMode = appearanceMode
        self.colorScheme = colorScheme
        self.surfaceTheme = surfaceTheme ?? SurfaceTheme.resolve(
            appearanceMode: appearanceMode,
            selectedTheme: .default,
            colorScheme: colorScheme
        )
    }

    var usesBrandSkin: Bool { surfaceTheme.isBrandSkin }

    var effectiveAppearance: NSAppearance? {
        switch appearanceMode {
        case .system:
            return nil
        case .light, .folbiCream:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        }
    }

    var background: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.primarySurface) : .textBackgroundColor
    }

    var gutterBackground: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.layeredSurface) : NSColor.secondaryLabelColor.withAlphaComponent(0.08)
    }

    var hunkBackground: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.layeredSurface) : .controlBackgroundColor
    }

    var dividerColor: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.divider) : .separatorColor
    }

    var primaryText: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.primaryText) : .labelColor
    }

    var secondaryText: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.secondaryText) : .secondaryLabelColor
    }

    var tertiaryText: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.secondaryText).withAlphaComponent(0.75) : .tertiaryLabelColor
    }

    var selectionBackground: NSColor {
        usesBrandSkin ? NSColor(surfaceTheme.selection) : .selectedTextBackgroundColor
    }

    func signColor(for kind: InlineDiffRow.Kind) -> NSColor {
        switch kind {
        case .context: return secondaryText
        case .deleted: return .systemRed
        case .added: return .systemGreen
        }
    }

    func contentBackground(for kind: InlineDiffRow.Kind) -> NSColor? {
        switch kind {
        case .deleted: return NSColor.systemRed.withAlphaComponent(0.15)
        case .added: return NSColor.systemGreen.withAlphaComponent(0.15)
        case .context: return nil
        }
    }

    func gutterBackground(for kind: InlineDiffRow.Kind, hasLine: Bool) -> NSColor {
        if hasLine {
            switch kind {
            case .deleted: return NSColor.systemRed.withAlphaComponent(0.25)
            case .added: return NSColor.systemGreen.withAlphaComponent(0.25)
            case .context: break
            }
        }
        return gutterBackground
    }
}

struct InlineDiffDocument {
    static let codeFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static let hunkFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let markerFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let lineHeight: CGFloat = 20

    let rows: [InlineDiffRow]
    let lineRanges: [NSRange]
    let attributedString: NSAttributedString

    init(rows: [InlineDiffRow], palette: InlineDiffPalette) {
        self.rows = rows

        var lineTexts: [String] = []
        lineTexts.reserveCapacity(rows.count)
        var totalUTF16 = 0
        for row in rows {
            let text = Self.displayText(for: row)
            lineTexts.append(text)
            totalUTF16 += text.utf16.count
        }
        if rows.count > 1 {
            totalUTF16 += rows.count - 1
        }

        var fullText = ""
        fullText.reserveCapacity(totalUTF16)
        var ranges: [NSRange] = []
        ranges.reserveCapacity(rows.count)
        var offset = 0
        for (index, text) in lineTexts.enumerated() {
            if index > 0 {
                fullText.append("\n")
                offset += 1
            }
            let length = text.utf16.count
            ranges.append(NSRange(location: offset, length: length))
            fullText.append(text)
            offset += length
        }
        self.lineRanges = ranges

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.minimumLineHeight = Self.lineHeight
        paragraphStyle.maximumLineHeight = Self.lineHeight
        paragraphStyle.lineBreakMode = .byClipping

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.codeFont,
            .foregroundColor: palette.primaryText,
            .paragraphStyle: paragraphStyle,
        ]

        let attributed = NSMutableAttributedString(string: fullText, attributes: baseAttributes)
        attributed.beginEditing()
        let hunkAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.hunkFont,
            .foregroundColor: palette.secondaryText,
            .paragraphStyle: paragraphStyle,
        ]
        let markerAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.markerFont,
            .foregroundColor: palette.tertiaryText,
            .paragraphStyle: paragraphStyle,
        ]
        for (index, row) in rows.enumerated() {
            let range = ranges[index]
            guard range.length > 0 else { continue }
            switch row {
            case .line:
                break
            case .hunkHeader:
                attributed.setAttributes(hunkAttributes, range: range)
            case .noNewlineMarker:
                attributed.setAttributes(markerAttributes, range: range)
            }
        }
        attributed.endEditing()
        self.attributedString = attributed
    }

    static func displayText(for row: InlineDiffRow) -> String {
        switch row {
        case .line(_, _, _, _, let text):
            return text
        case .hunkHeader(_, let text):
            return text
        case .noNewlineMarker:
            return "行尾无换行符"
        }
    }

    func rowIndex(forCharacterIndex charIndex: Int) -> Int? {
        guard !lineRanges.isEmpty else { return nil }
        var low = 0
        var high = lineRanges.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let range = lineRanges[mid]
            let lineEnd = NSMaxRange(range)
            if charIndex < range.location {
                high = mid - 1
            } else if charIndex > lineEnd {
                low = mid + 1
            } else {
                return mid
            }
        }
        return min(max(low, 0), lineRanges.count - 1)
    }

    func lineText(atRowIndex index: Int) -> String? {
        guard rows.indices.contains(index) else { return nil }
        return Self.displayText(for: rows[index])
    }
}

private struct InlineDiffCanvas: View {
    let patchText: String
    let rows: [InlineDiffRow]
    @Environment(\.appearanceMode) private var appearanceMode
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.surfaceTheme) private var surfaceTheme

    var body: some View {
        InlineDiffTextViewRepresentable(
            patchText: patchText,
            rows: rows,
            palette: InlineDiffPalette(
                appearanceMode: appearanceMode,
                colorScheme: colorScheme,
                surfaceTheme: surfaceTheme
            )
        )
    }
}

private struct InlineDiffTextViewRepresentable: NSViewRepresentable {
    let patchText: String
    let rows: [InlineDiffRow]
    let palette: InlineDiffPalette

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InlineDiffScrollView {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        ))
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        textContainer.lineFragmentPadding = 8
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let textView = InlineDiffTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = []
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainerInset = .zero
        textView.drawsBackground = true

        let scrollView = InlineDiffScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.findBarPosition = .aboveContent
        scrollView.documentView = textView

        let rulerView = InlineDiffGutterRulerView(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = rulerView
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        context.coordinator.attach(scrollView: scrollView, textView: textView, rulerView: rulerView)
        context.coordinator.update(patchText: patchText, rows: rows, palette: palette)
        return scrollView
    }

    func updateNSView(_ nsView: InlineDiffScrollView, context: Context) {
        context.coordinator.update(patchText: patchText, rows: rows, palette: palette)
    }

    final class Coordinator {
        private weak var scrollView: InlineDiffScrollView?
        private weak var textView: InlineDiffTextView?
        private weak var rulerView: InlineDiffGutterRulerView?
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var lastPatchText: String?
        private var lastPalette: InlineDiffPalette?

        deinit {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
        }

        func attach(
            scrollView: InlineDiffScrollView,
            textView: InlineDiffTextView,
            rulerView: InlineDiffGutterRulerView
        ) {
            self.scrollView = scrollView
            self.textView = textView
            self.rulerView = rulerView

            let contentView = scrollView.contentView
            contentView.postsBoundsChangedNotifications = true
            contentView.postsFrameChangedNotifications = true

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: contentView,
                queue: .main
            ) { [weak rulerView] _ in
                rulerView?.needsDisplay = true
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: contentView,
                queue: .main
            ) { [weak rulerView] _ in
                rulerView?.needsDisplay = true
            }
        }

        func update(patchText: String, rows: [InlineDiffRow], palette: InlineDiffPalette) {
            guard let scrollView, let textView, let rulerView else { return }
            let patchChanged = lastPatchText != patchText
            let paletteChanged = lastPalette != palette
            guard patchChanged || paletteChanged else { return }

            lastPatchText = patchText
            lastPalette = palette

            let document = InlineDiffDocument(rows: rows, palette: palette)
            scrollView.appearance = palette.effectiveAppearance
            scrollView.backgroundColor = palette.background
            textView.apply(document: document, rawPatchText: patchText, palette: palette)
            rulerView.apply(document: document, palette: palette)
        }
    }
}

final class InlineDiffScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let textView = documentView as? NSTextView else { return }
        let minWidth = max(contentView.bounds.width, 0)
        let minHeight = max(contentView.bounds.height, 0)
        if textView.minSize.width != minWidth || textView.minSize.height != minHeight {
            textView.minSize = NSSize(width: minWidth, height: minHeight)
            if textView.frame.width < minWidth || textView.frame.height < minHeight {
                textView.setFrameSize(NSSize(
                    width: max(textView.frame.width, minWidth),
                    height: max(textView.frame.height, minHeight)
                ))
            }
        }
        verticalRulerView?.needsDisplay = true
    }
}

final class InlineDiffTextView: NSTextView {
    private(set) var diffDocument = InlineDiffDocument(
        rows: [],
        palette: InlineDiffPalette(appearanceMode: .system, colorScheme: .light)
    )
    private(set) var rawPatchText = ""
    private var palette = InlineDiffPalette(appearanceMode: .system, colorScheme: .light)
    private var contextMenuRowIndex: Int?

    func apply(document: InlineDiffDocument, rawPatchText: String, palette: InlineDiffPalette) {
        self.diffDocument = document
        self.rawPatchText = rawPatchText
        self.palette = palette
        self.backgroundColor = palette.background
        self.selectedTextAttributes = [
            .backgroundColor: palette.selectionBackground,
            .foregroundColor: palette.primaryText,
        ]

        if let textStorage {
            textStorage.setAttributedString(document.attributedString)
        }
        if let layoutManager, let textContainer {
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let targetWidth = max(usedRect.width + textContainerInset.width * 2, minSize.width)
            let targetHeight = max(usedRect.height + textContainerInset.height * 2, minSize.height)
            setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !diffDocument.rows.isEmpty,
              let layoutManager,
              let textContainer,
              let textStorage
        else {
            return
        }

        let origin = textContainerOrigin
        let containerRect = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        guard let firstRow = diffDocument.rowIndex(forCharacterIndex: charRange.location) else { return }
        let upperChar = min(NSMaxRange(charRange), textStorage.length)
        var lastRow = diffDocument.rowIndex(forCharacterIndex: upperChar) ?? (diffDocument.rows.count - 1)
        if upperChar >= textStorage.length {
            lastRow = diffDocument.rows.count - 1
        }
        guard firstRow <= lastRow else { return }

        for rowIndex in firstRow...lastRow {
            let row = diffDocument.rows[rowIndex]
            let fillColor: NSColor?
            switch row {
            case .hunkHeader:
                fillColor = palette.hunkBackground
            case .line(_, let kind, _, _, _):
                fillColor = palette.contentBackground(for: kind)
            case .noNewlineMarker:
                fillColor = nil
            }
            guard let fillColor else { continue }
            guard let lineRect = lineFragmentRect(forRowAt: rowIndex, layoutManager: layoutManager, textStorage: textStorage) else {
                continue
            }
            let drawRect = NSRect(
                x: bounds.minX,
                y: lineRect.minY + origin.y,
                width: bounds.width,
                height: lineRect.height
            )
            if drawRect.intersects(rect) {
                fillColor.setFill()
                drawRect.fill()
            }
        }
    }

    func lineFragmentRect(
        forRowAt rowIndex: Int,
        layoutManager: NSLayoutManager,
        textStorage: NSTextStorage
    ) -> NSRect? {
        guard diffDocument.lineRanges.indices.contains(rowIndex) else { return nil }
        let range = diffDocument.lineRanges[rowIndex]
        if range.location < textStorage.length {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: range.location)
            guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
            return layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        }
        if range.location == textStorage.length {
            let extraRect = layoutManager.extraLineFragmentRect
            if !extraRect.isEmpty {
                return extraRect
            }
        }
        return nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)
        contextMenuRowIndex = diffDocument.rowIndex(forCharacterIndex: charIndex)

        let menu = super.menu(for: event) ?? NSMenu()
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        let copyLineItem = NSMenuItem(
            title: "复制当前行",
            action: #selector(copyCurrentLine(_:)),
            keyEquivalent: ""
        )
        copyLineItem.target = self
        menu.addItem(copyLineItem)

        let copyHunkItem = NSMenuItem(
            title: "复制当前 Hunk",
            action: #selector(copyCurrentHunk(_:)),
            keyEquivalent: ""
        )
        copyHunkItem.target = self
        menu.addItem(copyHunkItem)

        let copyPatchItem = NSMenuItem(
            title: "复制完整补丁",
            action: #selector(copyFullPatch(_:)),
            keyEquivalent: ""
        )
        copyPatchItem.target = self
        menu.addItem(copyPatchItem)
        return menu
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copyCurrentLine(_:)) {
            return currentLineTextForCopy() != nil
        }
        if menuItem.action == #selector(copyCurrentHunk(_:)) {
            return currentHunkTextForCopy() != nil
        }
        if menuItem.action == #selector(copyFullPatch(_:)) {
            return !rawPatchText.isEmpty
        }
        return super.validateMenuItem(menuItem)
    }

    func currentLineTextForCopy() -> String? {
        if let rowIndex = contextMenuRowIndex,
           let line = diffDocument.lineText(atRowIndex: rowIndex) {
            return line
        }
        let selection = selectedRange()
        guard let rowIndex = diffDocument.rowIndex(forCharacterIndex: selection.location) else {
            return nil
        }
        return diffDocument.lineText(atRowIndex: rowIndex)
    }

    func currentHunkTextForCopy() -> String? {
        if let rowIndex = contextMenuRowIndex,
           let hunk = InlineDiffParser.hunkText(forRowID: rowIndex, in: rawPatchText) {
            return hunk
        }
        let selection = selectedRange()
        guard let rowIndex = diffDocument.rowIndex(forCharacterIndex: selection.location) else {
            return nil
        }
        return InlineDiffParser.hunkText(forRowID: rowIndex, in: rawPatchText)
    }

    func selectedCleanText() -> String {
        let range = selectedRange()
        guard range.length > 0 else { return "" }
        let full = string as NSString
        guard NSMaxRange(range) <= full.length else { return "" }
        return full.substring(with: range)
    }

    @objc func copyCurrentLine(_ sender: Any?) {
        guard let line = currentLineTextForCopy() else { return }
        writeToPasteboard(line)
    }

    @objc func copyCurrentHunk(_ sender: Any?) {
        guard let hunk = currentHunkTextForCopy() else { return }
        writeToPasteboard(hunk)
    }

    @objc func copyFullPatch(_ sender: Any?) {
        guard !rawPatchText.isEmpty else { return }
        writeToPasteboard(rawPatchText)
    }

    private func writeToPasteboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

final class InlineDiffGutterRulerView: NSRulerView {
    static let lineNumberWidth: CGFloat = 44
    static let signWidth: CGFloat = 14
    static let totalWidth: CGFloat = lineNumberWidth * 2 + signWidth

    private static let lineNumberFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let signFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    private weak var diffTextView: InlineDiffTextView?
    private var diffDocument = InlineDiffDocument(
        rows: [],
        palette: InlineDiffPalette(appearanceMode: .system, colorScheme: .light)
    )
    private var palette = InlineDiffPalette(appearanceMode: .system, colorScheme: .light)

    init(scrollView: NSScrollView, textView: InlineDiffTextView) {
        self.diffTextView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = Self.totalWidth
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(document: InlineDiffDocument, palette: InlineDiffPalette) {
        self.diffDocument = document
        self.palette = palette
        self.needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        palette.background.setFill()
        rect.fill()

        let lineNumbersBandWidth = Self.lineNumberWidth * 2
        let gutterRect = NSRect(x: 0, y: rect.minY, width: lineNumbersBandWidth, height: rect.height)
        palette.gutterBackground.setFill()
        gutterRect.fill()

        guard let textView = diffTextView,
              let scrollView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              let textStorage = textView.textStorage,
              !diffDocument.rows.isEmpty
        else {
            drawDivider(in: rect)
            return
        }

        let origin = textView.textContainerOrigin
        let visibleTextRect = scrollView.contentView.bounds.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleTextRect, in: textContainer)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        guard let firstRow = diffDocument.rowIndex(forCharacterIndex: charRange.location) else {
            drawDivider(in: rect)
            return
        }
        let upperChar = min(NSMaxRange(charRange), textStorage.length)
        var lastRow = diffDocument.rowIndex(forCharacterIndex: upperChar) ?? (diffDocument.rows.count - 1)
        if upperChar >= textStorage.length {
            lastRow = diffDocument.rows.count - 1
        }

        let rightAlignedStyle = NSMutableParagraphStyle()
        rightAlignedStyle.alignment = .right
        let centeredStyle = NSMutableParagraphStyle()
        centeredStyle.alignment = .center

        let lineNumberAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.lineNumberFont,
            .foregroundColor: palette.secondaryText,
            .paragraphStyle: rightAlignedStyle,
        ]

        if firstRow <= lastRow {
            for rowIndex in firstRow...lastRow {
                guard let lineRect = textView.lineFragmentRect(
                    forRowAt: rowIndex,
                    layoutManager: layoutManager,
                    textStorage: textStorage
                ) else {
                    continue
                }
                let topInRuler = convert(NSPoint(x: 0, y: lineRect.minY + origin.y), from: textView).y
                let bottomInRuler = convert(NSPoint(x: 0, y: lineRect.maxY + origin.y), from: textView).y
                let rowRect = NSRect(
                    x: 0,
                    y: min(topInRuler, bottomInRuler),
                    width: bounds.width,
                    height: abs(bottomInRuler - topInRuler)
                )
                guard rowRect.intersects(rect) else { continue }

                switch diffDocument.rows[rowIndex] {
                case .hunkHeader:
                    palette.hunkBackground.setFill()
                    rowRect.fill()
                    drawCenteredText(
                        "...",
                        in: NSRect(x: 0, y: rowRect.minY, width: lineNumbersBandWidth - 6, height: rowRect.height),
                        attributes: lineNumberAttributes
                    )
                case .noNewlineMarker:
                    palette.gutterBackground.setFill()
                    NSRect(x: 0, y: rowRect.minY, width: lineNumbersBandWidth, height: rowRect.height).fill()
                    palette.background.setFill()
                    NSRect(x: lineNumbersBandWidth, y: rowRect.minY, width: Self.signWidth, height: rowRect.height).fill()
                case .line(_, let kind, let oldLine, let newLine, _):
                    let oldRect = NSRect(x: 0, y: rowRect.minY, width: Self.lineNumberWidth, height: rowRect.height)
                    palette.gutterBackground(for: kind, hasLine: oldLine != nil).setFill()
                    oldRect.fill()

                    let newRect = NSRect(x: Self.lineNumberWidth, y: rowRect.minY, width: Self.lineNumberWidth, height: rowRect.height)
                    palette.gutterBackground(for: kind, hasLine: newLine != nil).setFill()
                    newRect.fill()

                    let signRect = NSRect(x: lineNumbersBandWidth, y: rowRect.minY, width: Self.signWidth, height: rowRect.height)
                    (palette.contentBackground(for: kind) ?? palette.background).setFill()
                    signRect.fill()

                    if let oldLine {
                        drawCenteredText(
                            String(oldLine),
                            in: NSRect(x: 0, y: rowRect.minY, width: Self.lineNumberWidth - 6, height: rowRect.height),
                            attributes: lineNumberAttributes
                        )
                    }
                    if let newLine {
                        drawCenteredText(
                            String(newLine),
                            in: NSRect(x: Self.lineNumberWidth, y: rowRect.minY, width: Self.lineNumberWidth - 6, height: rowRect.height),
                            attributes: lineNumberAttributes
                        )
                    }
                    let signText: String
                    switch kind {
                    case .context: signText = " "
                    case .deleted: signText = "-"
                    case .added: signText = "+"
                    }
                    if signText != " " {
                        let signAttributes: [NSAttributedString.Key: Any] = [
                            .font: Self.signFont,
                            .foregroundColor: palette.signColor(for: kind),
                            .paragraphStyle: centeredStyle,
                        ]
                        drawCenteredText(signText, in: signRect, attributes: signAttributes)
                    }
                }
            }
        }

        drawDivider(in: rect)
    }

    private func drawDivider(in rect: NSRect) {
        palette.dividerColor.setFill()
        NSRect(x: Self.lineNumberWidth * 2 - 1, y: rect.minY, width: 1, height: rect.height).fill()
    }

    private func drawCenteredText(
        _ string: String,
        in rect: NSRect,
        attributes: [NSAttributedString.Key: Any]
    ) {
        let attributed = NSAttributedString(string: string, attributes: attributes)
        let size = attributed.size()
        let yOffset = rect.minY + floor((rect.height - size.height) / 2)
        attributed.draw(in: NSRect(x: rect.minX, y: yOffset, width: rect.width, height: size.height))
    }
}
