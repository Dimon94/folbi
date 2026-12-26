import AppKit
import SwiftUI
import XCTest
@testable import Folbi

final class DocumentStatusBarTests: XCTestCase {
    func testLayoutPolicyUsesTwoTierOnlyBelowThresholdWithActiveAlert() {
        XCTAssertEqual(
            DocumentStatusBarLayoutPolicy.resolve(width: 260, hasAlert: true),
            DocumentStatusBarLayoutPolicy(mode: .twoTier)
        )
        XCTAssertTrue(DocumentStatusBarLayoutPolicy.resolve(width: 260, hasAlert: true).isTwoTier)
        XCTAssertEqual(
            DocumentStatusBarLayoutPolicy.resolve(width: 519, hasAlert: true),
            DocumentStatusBarLayoutPolicy(mode: .twoTier)
        )
        XCTAssertEqual(
            DocumentStatusBarLayoutPolicy.resolve(width: 520, hasAlert: true),
            DocumentStatusBarLayoutPolicy(mode: .singleRow)
        )
        XCTAssertFalse(DocumentStatusBarLayoutPolicy.resolve(width: 720, hasAlert: true).isTwoTier)
        XCTAssertEqual(
            DocumentStatusBarLayoutPolicy.resolve(width: 260, hasAlert: false),
            DocumentStatusBarLayoutPolicy(mode: .singleRow)
        )
        XCTAssertEqual(
            DocumentStatusBarLayoutPolicy.resolve(width: 720, hasAlert: false),
            DocumentStatusBarLayoutPolicy(mode: .singleRow)
        )
    }

    func testPathFormatterReturnsWorkspaceRelativePathAndFallsBackOutsideRoot() {
        let rootURL = URL(fileURLWithPath: "/Users/test/Vault", isDirectory: true)
        let nestedURL = URL(fileURLWithPath: "/Users/test/Vault/notes/architecture.md")
        let topLevelURL = URL(fileURLWithPath: "/Users/test/Vault/README.md")
        let siblingPrefixURL = URL(fileURLWithPath: "/Users/test/Vault2/README.md")

        XCTAssertEqual(
            DocumentStatusBarPathFormatter.displayPath(for: nestedURL, rootURL: rootURL),
            "notes/architecture.md"
        )
        XCTAssertEqual(
            DocumentStatusBarPathFormatter.displayPath(for: topLevelURL, rootURL: rootURL),
            "README.md"
        )
        XCTAssertEqual(
            DocumentStatusBarPathFormatter.displayPath(for: siblingPrefixURL, rootURL: rootURL),
            "/Users/test/Vault2/README.md"
        )
        XCTAssertEqual(
            DocumentStatusBarPathFormatter.displayPath(for: nestedURL, rootURL: nil),
            "/Users/test/Vault/notes/architecture.md"
        )
    }

    func testAccessibilityMetadataMatchesExpectedVoiceOverLabelsAndHints() {
        XCTAssertEqual(DocumentStatusBarAccessibility.containerLabel, "文档状态栏")
        XCTAssertEqual(DocumentStatusBarAccessibility.unreadablePopoverLabel, "磁盘文件无法读取")
        XCTAssertEqual(DocumentStatusBarAccessibility.saveErrorPopoverLabel, "自动保存失败")
        XCTAssertFalse(DocumentStatusBarAccessibility.unreadablePopoverHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.saveErrorPopoverHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.overwriteDiskHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.reloadFromDiskHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.recreateFileHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.closeFileHint.isEmpty)
        XCTAssertFalse(DocumentStatusBarAccessibility.retrySaveHint.isEmpty)
    }

    @MainActor
    func testNarrowPaneDeletedOrMovedDirtyExpandsTwoTierWithoutHorizontalOverflow() {
        let model = WorkspaceModel()
        let documentURL = URL(fileURLWithPath: "/Users/test/Vault/notes/architecture.md")
        let tab = WorkspaceTab(content: .document(documentURL))
        tab.isDirty = true
        tab.externalDocumentState = .deletedOrMoved

        let theme = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light
        )
        let view = DocumentStatusBar(
            model: model,
            tab: tab,
            documentURL: documentURL,
            overrideWidth: 260
        )
        .environment(\.surfaceTheme, theme)
        .frame(width: 260)

        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 260, height: 120)
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(hostingView.fittingSize.width, 260.5)
        XCTAssertGreaterThan(hostingView.fittingSize.height, DocumentStatusBarLayoutPolicy.singleRowHeight)
    }

    @MainActor
    func testWidePaneNormalEditingStaysSingleRow26ptHeight() {
        let model = WorkspaceModel()
        let documentURL = URL(fileURLWithPath: "/Users/test/Vault/README.md")
        let tab = WorkspaceTab(content: .document(documentURL))
        tab.isDirty = true
        tab.externalDocumentState = .synced

        let theme = SurfaceTheme.resolve(
            appearanceMode: .light,
            selectedTheme: .default,
            colorScheme: .light
        )
        let view = DocumentStatusBar(
            model: model,
            tab: tab,
            documentURL: documentURL,
            overrideWidth: 720
        )
        .environment(\.surfaceTheme, theme)
        .frame(width: 720)

        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 720, height: 120)
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(hostingView.fittingSize.width, 720.5)
        XCTAssertEqual(
            hostingView.fittingSize.height,
            DocumentStatusBarLayoutPolicy.singleRowHeight,
            accuracy: 0.5
        )
    }
}
