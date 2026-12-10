import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let beginInlineRename = Notification.Name("FolbiBeginInlineRename")
    static let renameSelectedSidebarItem = Notification.Name("FolbiRenameSelectedSidebarItem")
}

enum FilenameStemSelection {
    static func range(for name: String, isDirectory: Bool) -> NSRange {
        let fullLength = (name as NSString).length
        guard !isDirectory, fullLength > 0 else {
            return NSRange(location: 0, length: fullLength)
        }
        let nsName = name as NSString
        let dotRange = nsName.range(of: ".", options: .backwards)
        guard dotRange.location != NSNotFound,
              dotRange.location > 0,
              dotRange.location < fullLength - 1 else {
            return NSRange(location: 0, length: fullLength)
        }
        return NSRange(location: 0, length: dotRange.location)
    }
}

enum InlineRenameSelection {
    static func selectedRange(for name: String, isDirectory: Bool) -> NSRange {
        FilenameStemSelection.range(for: name, isDirectory: isDirectory)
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
    let model: WorkspaceModel
    @ObservedObject var tree: WorkspaceTreeState
    var onFileActivated: @MainActor () -> Void = {}
    @Environment(\.appearanceMode) private var appearanceMode

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onFileActivated: onFileActivated)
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
        outlineView.emptyAreaContextMenuProvider = context.coordinator.emptyAreaContextMenu
        outlineView.onReclickSelectedNode = { [weak coordinator = context.coordinator] node in
            coordinator?.handleReclick(on: node)
        }
        outlineView.onReturnKey = { [weak coordinator = context.coordinator] in
            coordinator?.beginInlineRenameForSelectedItem()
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
            roots: tree.roots,
            revision: tree.treeRevision,
            selectedURL: tree.treeSelectionURL,
            usesBrandSkin: appearanceMode.usesBrandSkin
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.model = model
        context.coordinator.onFileActivated = onFileActivated
        if let outlineView = scrollView.documentView as? ContextOutlineView {
            outlineView.sidebarUndoManager = model.sidebarUndoManager
            outlineView.backgroundColor = appearanceMode.usesBrandSkin
                ? NSColor(BrandPalette.layeredSurface)
                : .controlBackgroundColor
        }
        context.coordinator.update(
            roots: tree.roots,
            revision: tree.treeRevision,
            selectedURL: tree.treeSelectionURL,
            usesBrandSkin: appearanceMode.usesBrandSkin
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
        private struct PendingViewUpdate {
            let roots: [FileNode]
            let revision: Int
            let selectedURL: URL?
            let usesBrandSkin: Bool
        }
        var model: WorkspaceModel
        var onFileActivated: @MainActor () -> Void
        weak var outlineView: NSOutlineView?
        private var roots: [FileNode] = []
        private var lastRevision = -1
        private var lastSelectedURL: URL?
        private var hasSynchronizedSelection = false
        private var isSynchronizingSelection = false
        private var usesBrandSkin = false
        private var selectionTask: Task<Void, Never>?
        private var editingNode: FileNode?
        private weak var editingTextField: NSTextField?
        private var isCancellingRename = false
        private var isCommittingRename = false
        private var deferredUpdate: PendingViewUpdate?
        private var renameCommandCancellables = Set<AnyCancellable>()

        init(model: WorkspaceModel, onFileActivated: @escaping @MainActor () -> Void = {}) {
            self.model = model
            self.onFileActivated = onFileActivated
            super.init()
            for name in [Notification.Name.renameSelectedSidebarItem, .beginInlineRename] {
                NotificationCenter.default
                    .publisher(for: name)
                    .sink { [weak self] _ in
                        Task { @MainActor [weak self] in
                            self?.beginInlineRenameForSelectedItem()
                        }
                    }
                    .store(in: &renameCommandCancellables)
            }
        }

        func update(roots: [FileNode], revision: Int, selectedURL: URL?, usesBrandSkin: Bool) {
            if editingNode != nil {
                deferredUpdate = PendingViewUpdate(
                    roots: roots,
                    revision: revision,
                    selectedURL: selectedURL,
                    usesBrandSkin: usesBrandSkin
                )
                return
            }
            applyUpdate(roots: roots, revision: revision, selectedURL: selectedURL, usesBrandSkin: usesBrandSkin)
        }

        private func applyUpdate(roots: [FileNode], revision: Int, selectedURL: URL?, usesBrandSkin: Bool) {
            let rootsChanged = roots != self.roots
            let skinChanged = usesBrandSkin != self.usesBrandSkin
            let revisionChanged = revision != lastRevision
            let treeChanged = rootsChanged || skinChanged || revisionChanged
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
            if treeChanged || !hasSynchronizedSelection || selectedURL != lastSelectedURL || !outlineViewMatchesSelection(selectedURL) {
                synchronizeSelection(to: selectedURL)
            }
        }

        private func flushDeferredUpdateIfNeeded() {
            guard editingNode == nil, let pending = deferredUpdate else { return }
            deferredUpdate = nil
            applyUpdate(
                roots: pending.roots,
                revision: pending.revision,
                selectedURL: pending.selectedURL,
                usesBrandSkin: pending.usesBrandSkin
            )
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
            if let textField = cell.textField {
                configureLabelAppearance(textField, isEditing: false)
                textField.stringValue = node.name
                textField.toolTip = node.url.path
                textField.textColor = usesBrandSkin ? NSColor(BrandPalette.primaryText) : .labelColor
            }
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
            lastSelectedURL = targetURL
            hasSynchronizedSelection = true
            model.treeSelectionURL = targetURL
            guard !node.isDirectory else { return }
            selectionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let opened = await self.model.openFile(at: targetURL)
                guard !Task.isCancelled else { return }
                if opened {
                    self.onFileActivated()
                } else if self.model.treeSelectionURL == targetURL {
                    self.model.treeSelectionURL = previousURL
                    self.synchronizeSelection(to: previousURL)
                }
            }
        }

        func handleReclick(on node: FileNode) {
            guard !node.isDirectory,
                  model.previewURL == node.url else { return }
            selectionTask?.cancel()
            let targetURL = node.url
            selectionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.model.openFile(at: targetURL)
            }
        }

        @MainActor @objc func handleClick() {
            guard let outlineView else { return }
            let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
            guard row >= 0 else { return }
            let previousSelectedRow = (outlineView as? ContextOutlineView)?.selectedRowBeforeMouseDown
            if let previousSelectedRow, previousSelectedRow != row {
                return
            }
            guard let node = outlineView.item(atRow: row) as? FileNode,
                  !node.isDirectory,
                  node.url == model.currentContent?.url else { return }
            onFileActivated()
            if previousSelectedRow == nil {
                handleReclick(on: node)
            }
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
            menu.addItem(.separator())
            menu.addItem(menuItem("复制绝对路径", action: #selector(copyAbsolutePath(_:)), node: node))
            menu.addItem(menuItem("复制相对路径", action: #selector(copyRelativePath(_:)), node: node))
            menu.addItem(menuItem("在 Finder 中显示", action: #selector(revealInFinder(_:)), node: node))
            if roots.contains(node) {
                menu.addItem(.separator())
                menu.addItem(menuItem("从侧边栏移除", action: #selector(removeRootFolder(_:)), node: node))
            } else {
                menu.addItem(.separator())
                menu.addItem(menuItem("重命名", action: #selector(renameItem(_:)), node: node))
                let trashMenuItem = menuItem("移到废纸篓", action: #selector(trashItem(_:)), node: node)
                trashMenuItem.keyEquivalent = "\u{8}"
                trashMenuItem.keyEquivalentModifierMask = .command
                menu.addItem(trashMenuItem)
            }
            return menu
        }

        func emptyAreaContextMenu() -> NSMenu {
            let menu = NSMenu()
            let item = NSMenuItem(
                title: "添加文件夹到侧边栏…",
                action: #selector(addRootFolder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
            return menu
        }

        @MainActor @objc private func addRootFolder(_ sender: NSMenuItem) {
            model.chooseFolderToAdd()
        }

        @MainActor func beginInlineRenameForSelectedItem() {
            guard let outlineView,
                  let selectedURL = model.treeSelectionURL,
                  model.isModifiableItem(at: selectedURL) else { return }
            guard let row = findRow(for: selectedURL, in: outlineView),
                  let node = outlineView.item(atRow: row) as? FileNode else { return }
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

        @MainActor func beginInlineRename(for node: FileNode) {
            guard !roots.contains(node), let outlineView else { return }
            if editingNode === node { return }
            if editingNode != nil {
                cancelInlineRename(restoreFocusToOutlineView: false)
            }

            var row = outlineView.row(forItem: node)
            if row < 0 {
                row = findRow(for: node.url, in: outlineView) ?? -1
            }
            guard row >= 0 else { return }

            outlineView.scrollRowToVisible(row)
            guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
                  let textField = cell.textField else { return }

            editingNode = node
            editingTextField = textField
            isCancellingRename = false
            isCommittingRename = false

            textField.stringValue = node.name
            configureLabelAppearance(textField, isEditing: true)
            outlineView.window?.makeFirstResponder(textField)
            if let editor = textField.currentEditor() {
                editor.selectedRange = FilenameStemSelection.range(for: node.name, isDirectory: node.isDirectory)
            }
        }

        private func cancelInlineRename(restoreFocusToOutlineView: Bool) {
            guard let node = editingNode, let textField = editingTextField else { return }
            isCancellingRename = true
            editingNode = nil
            editingTextField = nil
            textField.stringValue = node.name
            configureLabelAppearance(textField, isEditing: false)
            if restoreFocusToOutlineView {
                outlineView?.window?.makeFirstResponder(outlineView)
            }
            isCancellingRename = false
            flushDeferredUpdateIfNeeded()
        }

        private func commitInlineRename(restoreFocusToOutlineView: Bool) {
            guard let node = editingNode, let textField = editingTextField, !isCommittingRename else { return }
            isCommittingRename = true
            let targetURL = node.url
            let originalName = node.name
            let proposedName = textField.stringValue
            editingNode = nil
            editingTextField = nil
            configureLabelAppearance(textField, isEditing: false)
            if restoreFocusToOutlineView {
                outlineView?.window?.makeFirstResponder(outlineView)
            }
            isCommittingRename = false

            guard proposedName != originalName else {
                textField.stringValue = originalName
                flushDeferredUpdateIfNeeded()
                return
            }

            Task { @MainActor [weak self, weak textField] in
                guard let self else { return }
                let renamed = await self.model.renameItem(at: targetURL, to: proposedName)
                if !renamed {
                    textField?.stringValue = originalName
                }
                self.flushDeferredUpdateIfNeeded()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                cancelInlineRename(restoreFocusToOutlineView: true)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                commitInlineRename(restoreFocusToOutlineView: true)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard editingNode != nil, !isCancellingRename, !isCommittingRename else { return }
            commitInlineRename(restoreFocusToOutlineView: false)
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

        private func outlineViewMatchesSelection(_ url: URL?) -> Bool {
            guard let outlineView else { return true }
            guard let url else {
                return outlineView.selectedRowIndexes.isEmpty
            }
            let selectedRow = outlineView.selectedRow
            guard selectedRow >= 0, outlineView.selectedRowIndexes.count == 1 else {
                return false
            }
            return (outlineView.item(atRow: selectedRow) as? FileNode)?.url == url
        }

        private func synchronizeSelection(to url: URL?) {
            lastSelectedURL = url
            hasSynchronizedSelection = true
            guard let outlineView else { return }
            guard !outlineViewMatchesSelection(url) else { return }
            var row = findRow(for: url, in: outlineView)
            if row == nil, let url {
                expandAncestorsIfNeeded(for: url)
                row = findRow(for: url, in: outlineView)
            }
            let target = row.map { IndexSet(integer: $0) } ?? IndexSet()
            guard outlineView.selectedRowIndexes != target else { return }
            isSynchronizingSelection = true
            outlineView.selectRowIndexes(target, byExtendingSelection: false)
            isSynchronizingSelection = false
        }

        private func findRow(for url: URL?, in outlineView: NSOutlineView) -> Int? {
            guard let url else { return nil }
            return (0..<outlineView.numberOfRows).first { row in
                (outlineView.item(atRow: row) as? FileNode)?.url == url
            }
        }

        private func expandAncestorsIfNeeded(for url: URL) {
            guard let outlineView else { return }
            let standardized = url.standardizedFileURL
            guard let root = roots.first(where: { standardized.pathComponents.starts(with: $0.url.pathComponents) }) else {
                return
            }
            let relativeComponents = standardized.pathComponents.dropFirst(root.url.pathComponents.count)
            guard relativeComponents.count > 1 else { return }
            var currentNode = root
            outlineView.expandItem(currentNode)
            for component in relativeComponents.dropLast() {
                guard let children = try? currentNode.loadChildren(),
                      let next = children.first(where: { $0.name == component && $0.isDirectory }) else {
                    break
                }
                outlineView.expandItem(next)
                currentNode = next
            }
        }

        private func configureLabelAppearance(_ textField: NSTextField, isEditing: Bool) {
            textField.isEditable = isEditing
            textField.isSelectable = isEditing
            textField.isBezeled = isEditing
            textField.drawsBackground = isEditing
            textField.usesSingleLineMode = true
            textField.cell?.isScrollable = isEditing
            textField.lineBreakMode = isEditing ? .byClipping : .byTruncatingMiddle
            if isEditing {
                textField.bezelStyle = .roundedBezel
                textField.backgroundColor = usesBrandSkin ? NSColor(BrandPalette.surface) : .textBackgroundColor
                textField.focusRingType = .default
                textField.delegate = self
            } else {
                textField.backgroundColor = .clear
                textField.focusRingType = .none
                textField.delegate = nil
            }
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
    var emptyAreaContextMenuProvider: (() -> NSMenu)?
    var onReclickSelectedNode: ((FileNode) -> Void)?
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

    private(set) var selectedRowBeforeMouseDown: Int?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        let previouslySelectedRow = selectedRow
        selectedRowBeforeMouseDown = previouslySelectedRow
        defer { selectedRowBeforeMouseDown = nil }
        super.mouseDown(with: event)
        guard event.clickCount == 1,
              clickedRow >= 0,
              clickedRow == previouslySelectedRow,
              selectedRow == clickedRow,
              let node = item(atRow: clickedRow) as? FileNode else { return }
        onReclickSelectedNode?(node)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        if clickedRow >= 0, let node = item(atRow: clickedRow) as? FileNode {
            return contextMenuProvider?(node)
        }
        return emptyAreaContextMenuProvider?()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        if modifiers.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
            onReturnKey?()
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
