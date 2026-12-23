import AppKit
import XCTest
@testable import Folbi

@MainActor
final class MultiWindowTabsSplitTests: XCTestCase {
    func testMultiWindowRegistryTracksIndependentWorkspacesAndDispatchesUndoToActiveWindow() async throws {
        let rootA = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let rootB = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let suiteName = "MultiWindowTabsSplitTests.Registry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RecentFoldersStore(userDefaults: defaults)

        let fileA = rootA.appendingPathComponent("alpha.md")
        let fileB = rootB.appendingPathComponent("beta.md")
        try "alpha".write(to: fileA, atomically: true, encoding: .utf8)
        try "beta".write(to: fileB, atomically: true, encoding: .utf8)

        let registry = WorkspaceWindowRegistry()
        XCTAssertTrue(registry.claimLaunchRestoration())
        XCTAssertFalse(registry.claimLaunchRestoration())

        let windowA = WorkspaceModel(restoresPersistedRootsAtLaunch: true, recentFoldersStore: store)
        let windowB = WorkspaceModel(restoresPersistedRootsAtLaunch: false, recentFoldersStore: store)
        registry.register(windowA)
        registry.register(windowB)

        let openedA = await windowA.openRootFolder(rootA, presentsError: false)
        let openedB = await windowB.openRootFolder(rootB, presentsError: false)
        XCTAssertTrue(openedA)
        XCTAssertTrue(openedB)
        XCTAssertEqual(windowA.roots.map(\.url), [rootA])
        XCTAssertEqual(windowB.roots.map(\.url), [rootB])

        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(windowA.recentFolders, windowB.recentFolders)
        XCTAssertEqual(windowA.recentFolders.paths.first, rootB.path)

        let renamedA = await windowA.renameItem(at: fileA, to: "alpha-renamed.md", presentsError: false)
        XCTAssertTrue(renamedA)

        let delegate = AppDelegate(registry: registry)
        let undoItem = NSMenuItem(title: "Undo", action: #selector(AppDelegate.undo(_:)), keyEquivalent: "z")

        registry.markActive(windowB)
        XCTAssertFalse(delegate.validateMenuItem(undoItem))

        registry.markActive(windowA)
        XCTAssertTrue(delegate.validateMenuItem(undoItem))
        delegate.undo(nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))

        registry.unregister(windowA)
        XCTAssertEqual(registry.openWorkspaces.map(\.windowID), [windowB.windowID])
        XCTAssertEqual(registry.activeWorkspace?.windowID, windowB.windowID)
    }

    func testApplicationTerminationChecksAllOpenWindowsAndCancelsIfAnyWindowDeclines() async throws {
        let rootA = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        let rootB = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let fileA = rootA.appendingPathComponent("a.md")
        let fileB = rootB.appendingPathComponent("b.md")
        try "initial A".write(to: fileA, atomically: true, encoding: .utf8)
        try "initial B".write(to: fileB, atomically: true, encoding: .utf8)

        let windowA = WorkspaceModel(documentIODelay: .milliseconds(30))
        var windowBPrompted = 0
        let windowB = WorkspaceModel(
            documentIODelay: .milliseconds(30),
            abandonDocumentPrompt: { _, _ in
                windowBPrompted += 1
                return .cancel
            }
        )

        let openedA = await windowA.openDocument(at: fileA)
        let openedB = await windowB.openDocument(at: fileB)
        XCTAssertTrue(openedA)
        XCTAssertTrue(openedB)

        let registry = WorkspaceWindowRegistry()
        registry.register(windowA)
        registry.register(windowB)
        let delegate = AppDelegate(registry: registry)

        let cleanReply = delegate.handleTermination(for: [windowA, windowB]) { _ in
            XCTFail("clean windows should terminate immediately")
        }
        XCTAssertEqual(cleanReply, .terminateNow)

        windowA.text = "updated A"
        windowB.text = "local B"
        try "external B".write(to: fileB, atomically: true, encoding: .utf8)
        let conflictExpectation = expectation(description: "window B detects external conflict")
        let conflictCancellable = windowB.$externalDocumentState.dropFirst().filter { $0.hasIssue }.prefix(1).sink { _ in
            conflictExpectation.fulfill()
        }
        await fulfillment(of: [conflictExpectation], timeout: 2)
        withExtendedLifetime(conflictCancellable) {}

        let completed = expectation(description: "termination reply delivered")
        @MainActor
        final class ReplyBox {
            var value: Bool?
        }
        let replyBox = ReplyBox()
        let reply = delegate.handleTermination(for: [windowA, windowB]) { shouldTerminate in
            replyBox.value = shouldTerminate
            completed.fulfill()
        }
        XCTAssertEqual(reply, .terminateLater)
        await fulfillment(of: [completed], timeout: 3)

        XCTAssertEqual(replyBox.value, false)
        XCTAssertEqual(windowBPrompted, 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "updated A")
    }

    func testOpeningMultipleFilesCreatesIndependentTabsWithoutAbandoningDirtyBuffers() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileA = root.appendingPathComponent("a.swift")
        let fileB = root.appendingPathComponent("b.swift")
        let fileC = root.appendingPathComponent("c.md")
        try "let a = 1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "# C\n".write(to: fileC, atomically: true, encoding: .utf8)

        var promptCount = 0
        let model = WorkspaceModel(abandonDocumentPrompt: { _, _ in
            promptCount += 1
            return .discard
        })

        let result144 = await model.openFile(at: fileA)
        XCTAssertTrue(result144)
        model.text = "let a = 100\n"
        XCTAssertTrue(model.isDirty)

        let result148 = await model.openFile(at: fileB)
        XCTAssertTrue(result148)
        XCTAssertEqual(promptCount, 0)
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.documentURL, fileB.standardizedFileURL)
        XCTAssertFalse(model.isDirty)

        let tabA = try XCTUnwrap(model.tab(for: fileA))
        let tabB = try XCTUnwrap(model.tab(for: fileB))
        XCTAssertTrue(tabA.isDirty)
        XCTAssertEqual(tabA.text, "let a = 100\n")

        let result159 = await model.openFile(at: fileC)
        XCTAssertTrue(result159)
        XCTAssertEqual(model.tabs.count, 3)

        let result162 = await model.openFile(at: fileA)
        XCTAssertTrue(result162)
        XCTAssertEqual(model.tabs.count, 3)
        XCTAssertEqual(model.activeTabID, tabA.id)
        XCTAssertEqual(model.text, "let a = 100\n")
        XCTAssertTrue(model.isDirty)

        model.selectNextTab()
        XCTAssertEqual(model.activeTabID, tabB.id)
        model.selectPreviousTab()
        XCTAssertEqual(model.activeTabID, tabA.id)

        let result173 = await model.closeOtherTabs(keeping: tabA.id)
        XCTAssertTrue(result173)
        XCTAssertEqual(model.tabs.map(\.id), [tabA.id])
    }

    func testSplitPaneLifecycleAndDeduplicatedSharedBuffer() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let codeFile = root.appendingPathComponent("main.swift")
        let testFile = root.appendingPathComponent("tests.swift")
        let readmeFile = root.appendingPathComponent("README.md")
        try "code".write(to: codeFile, atomically: true, encoding: .utf8)
        try "tests".write(to: testFile, atomically: true, encoding: .utf8)
        try "# Readme\n".write(to: readmeFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel()
        let result188 = await model.openFile(at: codeFile)
        XCTAssertTrue(result188)
        let result189 = await model.openFile(at: testFile)
        XCTAssertTrue(result189)

        let codeTab = try XCTUnwrap(model.tab(for: codeFile))
        let testTab = try XCTUnwrap(model.tab(for: testFile))

        model.toggleSplitPane()
        XCTAssertEqual(model.splitMode, .splitTabs(secondaryTabID: codeTab.id, orientation: .horizontal))
        XCTAssertEqual(model.visibleTabIDs, [testTab.id, codeTab.id])

        model.toggleSplitOrientation()
        XCTAssertEqual(model.splitMode, .splitTabs(secondaryTabID: codeTab.id, orientation: .vertical))

        model.focusPane(.secondary)
        XCTAssertEqual(model.activeTabID, codeTab.id)
        model.text = "code edited in secondary"
        XCTAssertEqual(codeTab.text, "code edited in secondary")
        XCTAssertEqual(model.text, "code edited in secondary")

        model.openTabInSecondaryPane(id: testTab.id)
        XCTAssertEqual(model.primaryTabID, testTab.id)
        XCTAssertEqual(model.secondaryTab?.id, codeTab.id)
        XCTAssertEqual(model.focusedPane, .primary)
        XCTAssertEqual(model.tabs.count, 2)

        let result213 = await model.closeTab(id: testTab.id)
        XCTAssertTrue(result213)
        XCTAssertEqual(model.splitMode, .single)
        XCTAssertEqual(model.primaryTabID, codeTab.id)
        XCTAssertFalse(model.canSplitPane)
        model.toggleSplitPane()
        XCTAssertEqual(model.splitMode, .single)

        let result220 = await model.openFile(at: readmeFile)
        XCTAssertTrue(result220)
        let readmeTab = try XCTUnwrap(model.tab(for: readmeFile))
        model.openTabInSecondaryPane(id: readmeTab.id)
        XCTAssertEqual(model.splitMode, .markdownPreview(orientation: .vertical))
        XCTAssertEqual(model.focusedPane, .primary)
    }

    func testRenameAndTrashUpdateAllAffectedOpenTabs() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "MultiWindowTabsSplitTests.RenameTrash.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let docA = folder.appendingPathComponent("a.md")
        let docB = folder.appendingPathComponent("b.md")
        let outside = root.appendingPathComponent("keep.md")
        try "A".write(to: docA, atomically: true, encoding: .utf8)
        try "B".write(to: docB, atomically: true, encoding: .utf8)
        try "Keep".write(to: outside, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let result244 = await model.openRootFolder(root, presentsError: false)
        XCTAssertTrue(result244)
        let result245 = await model.openFile(at: docA)
        XCTAssertTrue(result245)
        let result246 = await model.openFile(at: docB)
        XCTAssertTrue(result246)
        let result247 = await model.openFile(at: outside)
        XCTAssertTrue(result247)

        let tabA = try XCTUnwrap(model.tab(for: docA))
        let tabB = try XCTUnwrap(model.tab(for: docB))
        tabA.text = "A dirty"
        model.openTabInSecondaryPane(id: tabB.id)

        let result254 = await model.renameItem(at: folder, to: "guides", presentsError: false)
        XCTAssertTrue(result254)
        let renamedFolder = root.appendingPathComponent("guides", isDirectory: true)
        let expectedA = renamedFolder.appendingPathComponent("a.md").standardizedFileURL
        let expectedB = renamedFolder.appendingPathComponent("b.md").standardizedFileURL

        XCTAssertEqual(tabA.documentURL, expectedA)
        XCTAssertEqual(tabA.text, "A dirty")
        XCTAssertTrue(tabA.isDirty)
        XCTAssertEqual(tabB.documentURL, expectedB)

        let savedA = await model.save(tab: tabA)
        XCTAssertTrue(savedA)
        let result266 = await model.trashItem(at: renamedFolder, presentsError: false)
        XCTAssertTrue(result266)
        XCTAssertNil(model.tab(for: expectedA))
        XCTAssertNil(model.tab(for: expectedB))
        XCTAssertEqual(model.tabs.map(\.url), [outside.standardizedFileURL])
        XCTAssertEqual(model.splitMode, .single)
    }

    func testEditorTabStripSplitVisibilityAndPreviewSuppression() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileA = root.appendingPathComponent("README.md")
        let fileB = root.appendingPathComponent("Architecture.md")
        let fileC = root.appendingPathComponent("Notes.md")
        try "# A".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B".write(to: fileB, atomically: true, encoding: .utf8)
        try "# C".write(to: fileC, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(restoresPersistedRootsAtLaunch: false)
        let openedA = await model.openFile(at: fileA)
        let openedB = await model.openFile(at: fileB)
        let openedC = await model.openFile(at: fileC)
        XCTAssertTrue(openedA)
        XCTAssertTrue(openedB)
        XCTAssertTrue(openedC)

        let tabA = try XCTUnwrap(model.tab(for: fileA))
        let tabB = try XCTUnwrap(model.tab(for: fileB))
        let tabC = try XCTUnwrap(model.tab(for: fileC))

        model.selectTab(id: tabA.id)
        model.openTabInSecondaryPane(id: tabB.id)
        model.focusPane(.primary)

        XCTAssertEqual(model.activeTabID, tabA.id)
        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabA.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))
        XCTAssertTrue(EditorTabStripView.isTabSplitVisible(tabID: tabB.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))
        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabC.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))

        model.focusPane(.secondary)
        XCTAssertEqual(model.activeTabID, tabB.id)
        XCTAssertTrue(EditorTabStripView.isTabSplitVisible(tabID: tabA.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))
        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabB.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))
        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabC.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: false))

        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabA.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: true))
        XCTAssertFalse(EditorTabStripView.isTabSplitVisible(tabID: tabB.id, activeTabID: model.activeTabID, visibleTabIDs: model.visibleTabIDs, isPreviewing: true))
    }

    func testEditorTabStripCloseTooltipAccessibilityAndOverflowState() {
        XCTAssertEqual(EditorTabStripView.closeButtonHelpText(isActive: true), "关闭标签页（⌘W）")
        XCTAssertEqual(EditorTabStripView.closeButtonHelpText(isActive: false), "关闭标签页")

        XCTAssertEqual(EditorTabStripView.tabAccessibilityValue(isActive: true, isSplitVisible: false), "当前标签页")
        XCTAssertEqual(EditorTabStripView.tabAccessibilityValue(isActive: false, isSplitVisible: true), "分栏可见")
        XCTAssertEqual(EditorTabStripView.tabAccessibilityValue(isActive: false, isSplitVisible: false), "")
        XCTAssertFalse(EditorTabStripView.tabAccessibilityHint(isActive: false, isSplitVisible: true).isEmpty)

        XCTAssertEqual(
            TabStripOverflowState.resolve(contentMinX: 0, contentMaxX: 300, viewportWidth: 400),
            TabStripOverflowState(hasLeadingOverflow: false, hasTrailingOverflow: false)
        )
        XCTAssertEqual(
            TabStripOverflowState.resolve(contentMinX: 0, contentMaxX: 520, viewportWidth: 400),
            TabStripOverflowState(hasLeadingOverflow: false, hasTrailingOverflow: true)
        )
        XCTAssertEqual(
            TabStripOverflowState.resolve(contentMinX: -40, contentMaxX: 480, viewportWidth: 400),
            TabStripOverflowState(hasLeadingOverflow: true, hasTrailingOverflow: true)
        )
        XCTAssertEqual(
            TabStripOverflowState.resolve(contentMinX: -120, contentMaxX: 400, viewportWidth: 400),
            TabStripOverflowState(hasLeadingOverflow: true, hasTrailingOverflow: false)
        )
    }

    func testUnifiedMarkdownPreviewPromotesFocusedSecondaryTabAndDismissesInOneAction() async throws {
        let root = try TemporaryDirectoryTestSupport.makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let swiftFile = root.appendingPathComponent("ContentView.swift")
        let markdownFile = root.appendingPathComponent("README.md")
        try "struct ContentView {}\n".write(to: swiftFile, atomically: true, encoding: .utf8)
        try "# Folbi\n".write(to: markdownFile, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(restoresPersistedRootsAtLaunch: false)
        let openedSwift = await model.openFile(at: swiftFile)
        let openedMarkdown = await model.openFile(at: markdownFile)
        XCTAssertTrue(openedSwift)
        XCTAssertTrue(openedMarkdown)

        let swiftTab = try XCTUnwrap(model.tab(for: swiftFile))
        let markdownTab = try XCTUnwrap(model.tab(for: markdownFile))

        model.selectTab(id: swiftTab.id)
        model.openTabInSecondaryPane(id: markdownTab.id)
        XCTAssertEqual(model.primaryTabID, swiftTab.id)
        XCTAssertEqual(model.secondaryTab?.id, markdownTab.id)
        XCTAssertEqual(model.focusedPane, .secondary)
        XCTAssertTrue(model.canPreviewActiveTab)
        XCTAssertFalse(model.isPreviewingMarkdown)

        model.toggleMarkdownPreview()
        XCTAssertEqual(model.primaryTabID, markdownTab.id)
        XCTAssertEqual(model.focusedPane, .primary)
        XCTAssertEqual(model.splitMode, .markdownPreview(orientation: .horizontal))
        XCTAssertTrue(model.isPreviewingMarkdown)

        model.openSplitPane(orientation: .vertical)
        XCTAssertEqual(model.splitOrientation, .vertical)
        XCTAssertEqual(model.splitMode, .markdownPreview(orientation: .vertical))

        model.toggleSplitPane()
        XCTAssertEqual(model.splitMode, .single)
        XCTAssertFalse(model.isPreviewingMarkdown)
        XCTAssertEqual(model.primaryTabID, markdownTab.id)

        model.openSplitPane(orientation: .horizontal)
        XCTAssertEqual(model.splitOrientation, .horizontal)
        XCTAssertEqual(model.splitMode, .splitTabs(secondaryTabID: swiftTab.id, orientation: .horizontal))
    }

    func testPaneHeaderPolicyToolbarHelpTextAndPlainTextViewFocusSync() {
        let docURL = URL(fileURLWithPath: "/tmp/README.md")
        let imageURL = URL(fileURLWithPath: "/tmp/diagram.png")
        let pdfURL = URL(fileURLWithPath: "/tmp/spec.pdf")
        let binURL = URL(fileURLWithPath: "/tmp/archive.bin")

        XCTAssertEqual(ContentView.splitControlHelpText(isSplit: false), "打开分栏（⌘\\）")
        XCTAssertEqual(ContentView.splitControlHelpText(isSplit: true), "关闭分栏（⌘\\）")

        XCTAssertFalse(ContentView.shouldShowPaneHeader(isSplit: false, content: .document(docURL)))
        XCTAssertTrue(ContentView.shouldShowPaneHeader(isSplit: true, content: .document(docURL)))
        XCTAssertTrue(ContentView.shouldShowPaneHeader(isSplit: false, content: .image(imageURL)))
        XCTAssertTrue(ContentView.shouldShowPaneHeader(isSplit: false, content: .readOnlyPreview(pdfURL, .pdf)))
        XCTAssertTrue(ContentView.shouldShowPaneHeader(isSplit: false, content: .unsupportedFile(binURL, reason: "Binary")))

        XCTAssertNil(ContentView.panePreviewBadgeTitle(for: .document(docURL)))
        XCTAssertEqual(ContentView.panePreviewBadgeTitle(for: .document(docURL), isMarkdownPreviewPane: true), "预览")
        XCTAssertEqual(ContentView.panePreviewBadgeTitle(for: .readOnlyPreview(pdfURL, .pdf)), "预览")
        XCTAssertNil(ContentView.panePreviewBadgeTitle(for: .image(imageURL)))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [],
            backing: .buffered,
            defer: false
        )
        let textView = PlainTextView(usingTextLayoutManager: false)
        window.contentView = textView
        var focusCount = 0
        textView.onFocus = {
            focusCount += 1
        }
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertEqual(focusCount, 1)
    }
}
