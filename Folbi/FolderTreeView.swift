import AppKit
import SwiftUI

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
    @Environment(\.appearanceMode) private var appearanceMode

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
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
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick)
        outlineView.contextMenuProvider = context.coordinator.contextMenu(for:)
        outlineView.onReclickSelectedNode = { [weak coordinator = context.coordinator] node in
            coordinator?.handleReclick(on: node)
        }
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
        (scrollView.documentView as? NSOutlineView)?.backgroundColor = appearanceMode.usesBrandSkin
            ? NSColor(BrandPalette.layeredSurface)
            : .controlBackgroundColor
        context.coordinator.update(
            roots: model.roots,
            revision: model.treeRevision,
            selectedURL: model.treeSelectionURL,
            usesBrandSkin: appearanceMode.usesBrandSkin
        )
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var model: WorkspaceModel
        weak var outlineView: NSOutlineView?
        private var roots: [FileNode] = []
        private var lastRevision = -1
        private var isSynchronizingSelection = false
        private var usesBrandSkin = false
        private var selectionTask: Task<Void, Never>?

        init(model: WorkspaceModel) {
            self.model = model
        }

        func update(roots: [FileNode], revision: Int, selectedURL: URL?, usesBrandSkin: Bool) {
            let rootsChanged = roots != self.roots
            if rootsChanged || revision != lastRevision || usesBrandSkin != self.usesBrandSkin {
                self.roots = roots
                lastRevision = revision
                self.usesBrandSkin = usesBrandSkin
                isSynchronizingSelection = true
                outlineView?.reloadData()
                for root in roots {
                    outlineView?.expandItem(root)
                }
                isSynchronizingSelection = false
            }
            synchronizeSelection(to: selectedURL)
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if item == nil { return roots.count }
            guard let node = item as? FileNode, node.isDirectory else { return 0 }
            do {
                return try node.loadChildren().count
            } catch {
                model.presentError(error, title: "无法读取文件夹")
                return 0
            }
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if item == nil { return roots[index] }
            guard let node = item as? FileNode else { return NSObject() }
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
            guard !node.isDirectory else { return }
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
            }
            return menu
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
    var onReclickSelectedNode: ((FileNode) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        let previouslySelectedRow = selectedRow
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
        guard clickedRow >= 0, let node = item(atRow: clickedRow) as? FileNode else { return nil }
        selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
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
