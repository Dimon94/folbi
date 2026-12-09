import AppKit
import SwiftUI

extension Notification.Name {
    static let beginInlineRename = Notification.Name("FolbiBeginInlineRename")
}

enum InlineRenameSelection {
    static func selectedRange(for name: String, isDirectory: Bool) -> NSRange {
        let nsName = name as NSString
        guard !isDirectory else {
            return NSRange(location: 0, length: nsName.length)
        }
        let dotRange = nsName.range(of: ".", options: .backwards)
        if dotRange.location != NSNotFound,
           dotRange.location > 0,
           dotRange.location < nsName.length - 1 {
            return NSRange(location: 0, length: dotRange.location)
        }
        return NSRange(location: 0, length: nsName.length)
    }
}

// 文件树图标三态（spec #25 §6）：文件夹 folder / 图片 photo / 其他文件 doc。
// 图片按扩展名粗判、小写不敏感，仅作显示提示，不做内容嗅探；打开判定仍按 spec §2。
// 已知并接受的不一致：无扩展名图片显示 doc。
enum FileTreeIcon {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "jpe", "gif", "heic", "heif", "webp"
    ]

    static func symbolName(for url: URL, isDirectory: Bool) -> String {
        if isDirectory { return "folder" }
        return imageExtensions.contains(url.pathExtension.lowercased()) ? "photo" : "doc"
    }
}

struct FolderTreeView: NSViewRepresentable {
    @ObservedObject var model: WorkspaceModel
    var onAlreadySelectedFileClick: (() -> Void)? = nil
    @Environment(\.appearanceMode) private var appearanceMode

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onAlreadySelectedFileClick: onAlreadySelectedFileClick)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outlineView = ContextOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.rowHeight = 22
        outlineView.indentationPerLevel = 14
        outlineView.style = .sourceList
        outlineView.dataSource = context.coordinator
        outlineView.delegate = context.coordinator
        outlineView.target = context.coordinator
        outlineView.action = #selector(Coordinator.handleClick)
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick)
        outlineView.contextMenuProvider = context.coordinator.contextMenu(for:)
        outlineView.onReturnKey = { [weak coordinator = context.coordinator] in
            coordinator?.beginInlineRenameForSelection()
        }
        outlineView.onTrashKey = { [weak coordinator = context.coordinator] in
            coordinator?.trashSelection()
        }
        outlineView.sidebarUndoManager = model.sidebarUndoManager
        outlineView.backgroundColor = appearanceMode.usesBrandSkin
            ? NSColor(BrandPalette.layeredSurface)
            : .controlBackgroundColor

        let scrollView = NSScrollView()
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        context.coordinator.outlineView = outlineView
        context.coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: appearanceMode.usesBrandSkin
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.model = model
        context.coordinator.onAlreadySelectedFileClick = onAlreadySelectedFileClick
        if let outlineView = scrollView.documentView as? ContextOutlineView {
            outlineView.sidebarUndoManager = model.sidebarUndoManager
            outlineView.backgroundColor = appearanceMode.usesBrandSkin
                ? NSColor(BrandPalette.layeredSurface)
                : .controlBackgroundColor
        }
        context.coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: appearanceMode.usesBrandSkin
        )
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
        var model: WorkspaceModel
        var onAlreadySelectedFileClick: (() -> Void)?
        weak var outlineView: NSOutlineView?
        private var roots: [FileNode] = []
        private var lastRevision = -1
        private var isSynchronizingSelection = false
        private var usesBrandSkin = false
        private var selectionTask: Task<Void, Never>?
        private var editingNode: FileNode?
        private var isCancelingInlineRename = false
        private var deferredUpdate: (roots: [FileNode], revision: Int, selectedURL: URL?, usesBrandSkin: Bool)?
        private var renameObserver: NSObjectProtocol?

        init(model: WorkspaceModel, onAlreadySelectedFileClick: (() -> Void)? = nil) {
            self.model = model
            self.onAlreadySelectedFileClick = onAlreadySelectedFileClick
            super.init()
            renameObserver = NotificationCenter.default.addObserver(
                forName: .beginInlineRename,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.beginInlineRenameForSelection()
                }
            }
        }

        deinit {
            if let renameObserver {
                NotificationCenter.default.removeObserver(renameObserver)
            }
        }

        func update(roots: [FileNode], revision: Int, selectedURL: URL?, usesBrandSkin: Bool) {
            if editingNode != nil {
                deferredUpdate = (roots, revision, selectedURL, usesBrandSkin)
                return
            }
            let rootsChanged = roots != self.roots
            let skinChanged = usesBrandSkin != self.usesBrandSkin
            let revisionChanged = revision != lastRevision
            if rootsChanged || skinChanged {
                self.roots = roots
                lastRevision = revision
                self.usesBrandSkin = usesBrandSkin
                performFullReload()
            } else if revisionChanged {
                let updateKind = model.treeUpdateKind(since: lastRevision)
                lastRevision = revision
                switch updateKind {
                case .none:
                    break
                case .fullReload:
                    performFullReload()
                case .reloadNodes(let nodes):
                    performTargetedReload(for: nodes)
                }
            }
            synchronizeSelection(to: selectedURL)
        }

        private func performFullReload() {
            isSynchronizingSelection = true
            outlineView?.reloadData()
            for root in roots {
                outlineView?.expandItem(root)
            }
            isSynchronizingSelection = false
        }

        private func performTargetedReload(for nodes: [FileNode]) {
            guard let outlineView else { return }
            let targets = deduplicatedAttachedNodes(from: nodes)
            guard !targets.isEmpty else { return }
            isSynchronizingSelection = true
            for node in targets where outlineView.row(forItem: node) >= 0 {
                outlineView.reloadItem(node, reloadChildren: true)
            }
            isSynchronizingSelection = false
        }

        private func deduplicatedAttachedNodes(from nodes: [FileNode]) -> [FileNode] {
            var unique: [FileNode] = []
            var seen = Set<ObjectIdentifier>()
            for node in nodes where isAttached(node) {
                if seen.insert(ObjectIdentifier(node)).inserted {
                    unique.append(node)
                }
            }
            let sorted = unique.sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
            var result: [FileNode] = []
            var acceptedPaths: [[String]] = []
            for node in sorted {
                let components = node.url.pathComponents
                let coveredByAncestor = acceptedPaths.contains { components.starts(with: $0) }
                if !coveredByAncestor {
                    result.append(node)
                    acceptedPaths.append(components)
                }
            }
            return result
        }

        private func isAttached(_ target: FileNode) -> Bool {
            for root in roots {
                if root === target {
                    return true
                }
                let base = root.url.pathComponents
                let targetComponents = target.url.pathComponents
                guard targetComponents.starts(with: base) else { continue }
                if root.loadedNode(relativePath: targetComponents.dropFirst(base.count)) === target {
                    return true
                }
            }
            return false
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if item == nil { return roots.count }
            guard let node = item as? FileNode, node.isDirectory else { return 0 }
            if let children = node.children {
                return children.count
            }
            model.loadChildrenIfNeeded(for: node)
            return 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if item == nil { return roots[index] }
            guard let node = item as? FileNode else { return NSObject() }
            if let children = node.children {
                return index < children.count ? children[index] : NSObject()
            }
            do {
                return try node.loadChildren()[index]
            } catch {
                model.presentError(error, title: "无法读取文件夹")
                return NSObject()
            }
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? FileNode)?.isDirectory == true
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? FileNode else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("FileCell")
            let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView)
                ?? makeCell(identifier: identifier)
            cell.textField?.stringValue = node.name
            cell.textField?.toolTip = node.url.path
            cell.textField?.textColor = usesBrandSkin ? NSColor(BrandPalette.primaryText) : .labelColor
            cell.imageView?.image = NSImage(
                systemSymbolName: FileTreeIcon.symbolName(for: node.url, isDirectory: node.isDirectory),
                accessibilityDescription: nil
            )
            cell.imageView?.contentTintColor = usesBrandSkin
                ? NSColor(node.isDirectory ? BrandPalette.folderGreen : BrandPalette.secondaryText)
                : nil
            cell.setAccessibilityLabel(node.name)
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let row = ContextRowView()
            row.selectionColor = usesBrandSkin ? NSColor(BrandPalette.selection) : nil
            return row
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSynchronizingSelection,
                  let outlineView,
                  outlineView.selectedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.selectedRow) as? FileNode else { return }
            selectionTask?.cancel()
            let previousURL = model.treeSelectionURL
            let targetURL = node.url
            model.treeSelectionURL = targetURL
            if node.isDirectory {
                model.dismissUnsupportedSelectionNotice()
                return
            }
            selectionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let opened = await self.model.openFile(at: targetURL)
                guard !Task.isCancelled else { return }
                if !opened, self.model.treeSelectionURL == targetURL {
                    self.model.treeSelectionURL = previousURL
                    self.synchronizeSelection(to: previousURL)
                }
            }
        }

        @MainActor @objc func handleClick() {
            guard let outlineView,
                  outlineView.clickedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.clickedRow) as? FileNode,
                  !node.isDirectory,
                  node.url == model.treeSelectionURL,
                  node.url == model.currentContent?.url else { return }
            onAlreadySelectedFileClick?()
        }

        @objc func handleDoubleClick() {
            guard let outlineView,
                  outlineView.clickedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.clickedRow) as? FileNode,
                  node.isDirectory else { return }
            outlineView.isItemExpanded(node) ? outlineView.collapseItem(node) : outlineView.expandItem(node)
        }

        func contextMenu(for node: FileNode) -> NSMenu {
            let menu = NSMenu()
            menu.addItem(menuItem("新建文件…", action: #selector(createFile(_:)), node: node))
            menu.addItem(menuItem("新建文件夹…", action: #selector(createFolder(_:)), node: node))
            if !roots.contains(node) {
                menu.addItem(.separator())
                menu.addItem(menuItem("重命名", action: #selector(renameItem(_:)), node: node))
                let trashMenuItem = menuItem("移到废纸篓", action: #selector(trashItem(_:)), node: node)
                trashMenuItem.keyEquivalent = "\u{8}"
                trashMenuItem.keyEquivalentModifierMask = .command
                menu.addItem(trashMenuItem)
            }
            menu.addItem(.separator())
            menu.addItem(menuItem("复制绝对路径", action: #selector(copyAbsolutePath(_:)), node: node))
            menu.addItem(menuItem("复制相对路径", action: #selector(copyRelativePath(_:)), node: node))
            menu.addItem(menuItem("在 Finder 中显示", action: #selector(revealInFinder(_:)), node: node))
            if roots.contains(node) {
                menu.addItem(.separator())
                menu.addItem(menuItem("从侧边栏移除", action: #selector(removeRootFolder(_:)), node: node))
            }
            return menu
        }

        @MainActor func beginInlineRenameForSelection() {
            guard let outlineView else { return }
            let targetNode: FileNode?
            if outlineView.selectedRow >= 0,
               let selected = outlineView.item(atRow: outlineView.selectedRow) as? FileNode {
                targetNode = selected
            } else if let selectedURL = model.treeSelectionURL {
                let row = (0..<outlineView.numberOfRows).first { row in
                    (outlineView.item(atRow: row) as? FileNode)?.url == selectedURL
                }
                targetNode = row.flatMap { outlineView.item(atRow: $0) as? FileNode }
            } else {
                targetNode = nil
            }
            guard let node = targetNode, !roots.contains(node) else { return }
            beginInlineRename(for: node)
        }

        @MainActor func trashSelection() {
            guard let outlineView,
                  outlineView.selectedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.selectedRow) as? FileNode,
                  !roots.contains(node) else { return }
            let url = node.url
            Task {
                _ = await model.trashItem(at: url)
            }
        }

        @MainActor private func beginInlineRename(for node: FileNode) {
            guard !roots.contains(node),
                  let outlineView else { return }
            let row = outlineView.row(forItem: node)
            guard row >= 0 else { return }
            outlineView.scrollRowToVisible(row)
            guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
                  let textField = cell.textField else { return }

            editingNode = node
            isCancelingInlineRename = false
            textField.delegate = self
            textField.isEditable = true
            textField.isSelectable = true
            textField.isBezeled = true
            textField.drawsBackground = true
            outlineView.window?.makeFirstResponder(textField)
            if let editor = outlineView.window?.fieldEditor(false, for: textField) {
                editor.selectedRange = InlineRenameSelection.selectedRange(
                    for: node.name,
                    isDirectory: node.isDirectory
                )
            }
        }

        @MainActor @objc private func renameItem(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                beginInlineRename(for: node)
            }
        }

        @MainActor @objc private func trashItem(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode, !roots.contains(node) {
                let url = node.url
                Task {
                    _ = await model.trashItem(at: url)
                }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                isCancelingInlineRename = true
                if let node = editingNode {
                    control.stringValue = node.name
                }
                outlineView?.window?.makeFirstResponder(outlineView)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                outlineView?.window?.makeFirstResponder(outlineView)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let textField = obj.object as? NSTextField,
                  let node = editingNode else { return }
            let newName = textField.stringValue
            let canceled = isCancelingInlineRename
            isCancelingInlineRename = false
            finishInlineRenameUI(textField: textField)
            if canceled || newName == node.name {
                textField.stringValue = node.name
                applyDeferredUpdateIfNeeded()
                return
            }
            let originalURL = node.url
            let originalName = node.name
            Task { @MainActor [weak self] in
                guard let self else { return }
                let renamed = await self.model.renameItem(at: originalURL, to: newName)
                if !renamed {
                    textField.stringValue = originalName
                }
                self.applyDeferredUpdateIfNeeded()
            }
        }

        private func finishInlineRenameUI(textField: NSTextField) {
            editingNode = nil
            textField.delegate = nil
            textField.isEditable = false
            textField.isSelectable = false
            textField.isBezeled = false
            textField.drawsBackground = false
        }

        private func applyDeferredUpdateIfNeeded() {
            guard editingNode == nil, let pending = deferredUpdate else { return }
            deferredUpdate = nil
            update(
                roots: pending.roots,
                revision: pending.revision,
                selectedURL: pending.selectedURL,
                usesBrandSkin: pending.usesBrandSkin
            )
        }
        @MainActor @objc private func removeRootFolder(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                let url = node.url
                Task {
                    _ = await model.removeRootFolder(url)
                }
            }
        }

        @MainActor @objc private func createFile(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                model.createItem(isDirectory: false, relativeTo: node.url)
            }
        }

        @MainActor @objc private func createFolder(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                model.createItem(isDirectory: true, relativeTo: node.url)
            }
        }

        @MainActor @objc private func copyAbsolutePath(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                model.copyAbsolutePath(node.url)
            }
        }

        @MainActor @objc private func copyRelativePath(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                model.copyRootRelativePath(node.url)
            }
        }

        @MainActor @objc private func revealInFinder(_ sender: NSMenuItem) {
            if let node = sender.representedObject as? FileNode {
                model.revealInFinder(node.url)
            }
        }

        private func synchronizeSelection(to url: URL?) {
            guard let outlineView else { return }
            let row = (0..<outlineView.numberOfRows).first { row in
                (outlineView.item(atRow: row) as? FileNode)?.url == url
            }
            let target = row.map { IndexSet(integer: $0) } ?? IndexSet()
            guard outlineView.selectedRowIndexes != target else { return }
            isSynchronizingSelection = true
            outlineView.selectRowIndexes(target, byExtendingSelection: false)
            isSynchronizingSelection = false
        }

        private func menuItem(_ title: String, action: Selector, node: FileNode) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = node
            return item
        }

        private func makeCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            let label = NSTextField(labelWithString: "")
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingMiddle
            cell.addSubview(icon)
            cell.addSubview(label)
            cell.imageView = icon
            cell.textField = label
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
    }
}

private final class ContextOutlineView: NSOutlineView {
    var contextMenuProvider: ((FileNode) -> NSMenu)?
    var onReturnKey: (@MainActor () -> Void)?
    var onTrashKey: (@MainActor () -> Void)?
    weak var sidebarUndoManager: UndoManager?

    override var undoManager: UndoManager? {
        sidebarUndoManager
    }

    @objc func undo(_ sender: Any?) {
        sidebarUndoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        sidebarUndoManager?.redo()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) {
            return sidebarUndoManager?.canUndo == true
        }
        if item.action == #selector(redo(_:)) {
            return sidebarUndoManager?.canRedo == true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.isEmpty && (event.keyCode == 36 || event.keyCode == 76),
           let onReturnKey {
            onReturnKey()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command && event.keyCode == 51,
           window?.firstResponder === self,
           let onTrashKey {
            onTrashKey()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        guard clickedRow >= 0, let node = item(atRow: clickedRow) as? FileNode else { return nil }
        return contextMenuProvider?(node)
    }
}

private final class ContextRowView: NSTableRowView {
    var selectionColor: NSColor?

    override func drawSelection(in dirtyRect: NSRect) {
        guard let selectionColor else {
            super.drawSelection(in: dirtyRect)
            return
        }
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}
