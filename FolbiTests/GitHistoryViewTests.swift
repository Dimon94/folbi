import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Folbi

final class GitHistoryViewTests: XCTestCase {
    @MainActor
    func testCreamDiffUsesBrandSurfaceForHunkAndContextGutter() throws {
        let surfaceTheme = SurfaceTheme.resolve(
            appearanceMode: .folbiCream,
            selectedTheme: .default,
            colorScheme: .light
        )
        let hostingView = NSHostingView(rootView:
            VStack(spacing: 0) {
                InlineDiffView(patchText: "@@ -1 +1 @@\n 上下文\n")
                    .frame(height: 80)
                BrandPalette.layeredSurface
                    .frame(height: 10)
            }
                .environment(\.appearanceMode, .folbiCream)
                .environment(\.surfaceTheme, surfaceTheme)
                .frame(width: 240, height: 90)
                .background(BrandPalette.surface)
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 240, height: 90)
        hostingView.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(firstDescendant(of: InlineDiffScrollView.self, in: hostingView))
        let textView = try XCTUnwrap(scrollView.documentView as? InlineDiffTextView)
        let rulerView = try XCTUnwrap(scrollView.verticalRulerView as? InlineDiffGutterRulerView)
        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertTrue(textView.usesFindBar)
        XCTAssertTrue(scrollView.hasVerticalRuler)
        XCTAssertTrue(scrollView.rulersVisible)
        XCTAssertEqual(rulerView.ruleThickness, InlineDiffGutterRulerView.totalWidth)

        let bitmap = try XCTUnwrap(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let expected = try XCTUnwrap(bitmap.colorAt(x: 200, y: 5)?.usingColorSpace(.deviceRGB))
        let brandPixelsByRow = (0..<bitmap.pixelsHigh).map { y in
            (0..<bitmap.pixelsWide).count { x in
                bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) == expected
            }
        }
        let referenceRows = bitmap.pixelsHigh / 9
        let hunkRows = brandPixelsByRow.count { $0 >= bitmap.pixelsWide * 2 / 3 }
        let hasGutterRow = brandPixelsByRow.contains {
            $0 >= bitmap.pixelsWide / 4 && $0 < bitmap.pixelsWide / 2
        }

        XCTAssertGreaterThan(hunkRows, referenceRows)
        XCTAssertTrue(hasGutterRow)
    }

    @MainActor
    func testDocumentCleanMultiLineCopyExcludesLineNumbersAndSigns() {
        let patch = patchText([
            "diff --git a/a.swift b/a.swift",
            "index 1111111..2222222 100644",
            "--- a/a.swift",
            "+++ b/a.swift",
            "@@ -10,3 +10,3 @@",
            " let keep = 1",
            "-let oldValue = 2",
            "+let newValue = 3",
            " return newValue",
        ])
        let rows = InlineDiffParser.rows(from: patch)
        let palette = InlineDiffPalette(appearanceMode: .folbiCream, colorScheme: .light)
        let document = InlineDiffDocument(rows: rows, palette: palette)

        XCTAssertEqual(
            document.attributedString.string,
            [
                "@@ -10,3 +10,3 @@",
                "let keep = 1",
                "let oldValue = 2",
                "let newValue = 3",
                "return newValue",
            ].joined(separator: "\n")
        )
        XCTAssertEqual(document.lineText(atRowIndex: 2), "let oldValue = 2")
        XCTAssertEqual(document.lineText(atRowIndex: 3), "let newValue = 3")

        let textView = makeDiffTextView()
        textView.apply(document: document, rawPatchText: patch, palette: palette)

        let deletedRange = document.lineRanges[2]
        let contextRange = document.lineRanges[4]
        let selectionRange = NSRange(
            location: deletedRange.location,
            length: NSMaxRange(contextRange) - deletedRange.location
        )
        textView.setSelectedRange(selectionRange)
        XCTAssertEqual(
            textView.selectedCleanText(),
            "let oldValue = 2\nlet newValue = 3\nreturn newValue"
        )
    }

    @MainActor
    func testDiffTextViewCopyCurrentLineAndCopyFullPatch() {
        let patch = patchText([
            "@@ -1,2 +1,2 @@",
            "-old line",
            "+new line",
        ])
        let rows = InlineDiffParser.rows(from: patch)
        let palette = InlineDiffPalette(appearanceMode: .light, colorScheme: .light)
        let document = InlineDiffDocument(rows: rows, palette: palette)
        let textView = makeDiffTextView()
        textView.apply(document: document, rawPatchText: patch, palette: palette)

        textView.setSelectedRange(NSRange(location: document.lineRanges[2].location, length: 0))
        textView.copyCurrentLine(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "new line")

        textView.copyFullPatch(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), patch)
    }

    func testDiffPaletteSynchronizesAcrossAppearanceModes() {
        let systemLight = InlineDiffPalette(appearanceMode: .system, colorScheme: .light)
        let light = InlineDiffPalette(appearanceMode: .light, colorScheme: .light)
        let dark = InlineDiffPalette(appearanceMode: .dark, colorScheme: .dark)
        let cream = InlineDiffPalette(appearanceMode: .folbiCream, colorScheme: .light)

        XCTAssertFalse(systemLight.usesBrandSkin)
        XCTAssertNil(systemLight.effectiveAppearance)
        XCTAssertEqual(light.effectiveAppearance?.name, .aqua)
        XCTAssertEqual(dark.effectiveAppearance?.name, .darkAqua)
        XCTAssertTrue(cream.usesBrandSkin)
        XCTAssertEqual(cream.effectiveAppearance?.name, .aqua)
        XCTAssertEqual(cream.background, NSColor(BrandPalette.surface))
        XCTAssertEqual(cream.gutterBackground, NSColor(BrandPalette.layeredSurface))
        XCTAssertEqual(cream.hunkBackground, NSColor(BrandPalette.layeredSurface))
    }

    func testCommitMetadataFormattingAndTooltip() {
        let hash = String(repeating: "a", count: 40)
        let commitWithEmail = GitCommit(
            hash: hash,
            authorName: "Dimon",
            authorEmail: "dimon@folbi.app",
            authorDate: Date(timeIntervalSince1970: 1_700_000_000),
            subject: "优化历史视图差异栏滚动性能并修复超长主题截断问题"
        )
        XCTAssertEqual(GitHistoryView.authorDisplayText(for: commitWithEmail), "Dimon <dimon@folbi.app>")
        XCTAssertEqual(
            GitHistoryView.commitTooltip(for: commitWithEmail),
            "优化历史视图差异栏滚动性能并修复超长主题截断问题\nDimon <dimon@folbi.app>\n\(hash)"
        )

        let commitWithoutEmail = GitCommit(
            hash: hash,
            authorName: "Dimon",
            authorEmail: "",
            authorDate: Date(timeIntervalSince1970: 1_700_000_000),
            subject: "Short subject"
        )
        XCTAssertEqual(GitHistoryView.authorDisplayText(for: commitWithoutEmail), "Dimon")
        XCTAssertEqual(
            GitHistoryView.commitTooltip(for: commitWithoutEmail),
            "Short subject\nDimon\n\(hash)"
        )
    }

    @MainActor
    private func makeDiffTextView() -> InlineDiffTextView {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        return InlineDiffTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200), textContainer: textContainer)
    }

    @MainActor
    private func firstDescendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
        if let match = view as? T {
            return match
        }
        for subview in view.subviews {
            if let match = firstDescendant(of: type, in: subview) {
                return match
            }
        }
        return nil
    }

    @MainActor
    func testSelectionBackgroundReplacesAndRestoresNativeHighlight() throws {
        let row = NSTableRowView()
        let background = HistoryListSelectionBackgroundView()
        row.addSubview(background)

        background.update(isSelected: true, usesBrandSkin: true)
        XCTAssertEqual(row.selectionHighlightStyle, .none)
        XCTAssertEqual(background.layer?.backgroundColor, NSColor(BrandPalette.selection).cgColor)

        background.update(isSelected: false, usesBrandSkin: false)
        XCTAssertEqual(row.selectionHighlightStyle, .regular)
        XCTAssertEqual(background.layer?.backgroundColor, NSColor.clear.cgColor)
    }

    /// 删除行与新增行按 patch 顺序各占一行，不配对到同一行；上下文行同时带旧/新行号。
    /// 行号自 hunk 头起点逐行推进：删除推旧侧，新增推新侧。
    func testRowsEmitDeletionsThenAdditionsSequentially() {
        let patch = patchText([
            "diff --git a/笔记.txt b/笔记.txt",
            "index 1111111..2222222 100644",
            "--- a/笔记.txt",
            "+++ b/笔记.txt",
            "@@ -1,4 +1,4 @@",
            " 上下文",
            "-旧一",
            "-旧二",
            "+新一",
            "+新二",
            "+新三",
            " 尾行",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ -1,4 +1,4 @@"),
            .line(id: 1, kind: .context, oldLine: 1, newLine: 1, text: "上下文"),
            .line(id: 2, kind: .deleted, oldLine: 2, newLine: nil, text: "旧一"),
            .line(id: 3, kind: .deleted, oldLine: 3, newLine: nil, text: "旧二"),
            .line(id: 4, kind: .added, oldLine: nil, newLine: 2, text: "新一"),
            .line(id: 5, kind: .added, oldLine: nil, newLine: 3, text: "新二"),
            .line(id: 6, kind: .added, oldLine: nil, newLine: 4, text: "新三"),
            .line(id: 7, kind: .context, oldLine: 4, newLine: 5, text: "尾行"),
        ])
    }

    /// 文件头行（diff --git / new file mode / index / --- / +++）不产生差异行；
    /// 根提交式全新增 patch 的内容行全是新增行，行号从 + 起点开始。
    func testRowsSkipFileHeadersAndRenderNewFileAsAdditions() {
        let patch = patchText([
            "diff --git a/新增.txt b/新增.txt",
            "new file mode 100644",
            "index 0000000..1111111",
            "--- /dev/null",
            "+++ b/新增.txt",
            "@@ -0,0 +1,2 @@",
            "+甲",
            "+乙",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ -0,0 +1,2 @@"),
            .line(id: 1, kind: .added, oldLine: nil, newLine: 1, text: "甲"),
            .line(id: 2, kind: .added, oldLine: nil, newLine: 2, text: "乙"),
        ])
    }

    /// hunk 头重启行号：上一 hunk 末尾的删除不与下一 hunk 开头的新增混号。
    func testRowsRestartLineNumbersAtHunkBoundary() {
        let patch = patchText([
            "diff --git a/f.txt b/f.txt",
            "index 1111111..2222222 100644",
            "--- a/f.txt",
            "+++ b/f.txt",
            "@@ -1 +0,0 @@",
            "-甲",
            "@@ -3,0 +4 @@",
            "+乙",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ -1 +0,0 @@"),
            .line(id: 1, kind: .deleted, oldLine: 1, newLine: nil, text: "甲"),
            .hunkHeader(id: 2, text: "@@ -3,0 +4 @@"),
            .line(id: 3, kind: .added, oldLine: nil, newLine: 4, text: "乙"),
        ])
    }

    /// `\` 开头标记行成为整宽标记行，不推进行号；hunk 内无法识别的行按上下文行透传，不丢信息。
    func testRowsEmitNoNewlineMarkerAndPassThroughUnrecognizedLines() {
        let patch = patchText([
            "diff --git a/f.txt b/f.txt",
            "index 1111111..2222222 100644",
            "--- a/f.txt",
            "+++ b/f.txt",
            "@@ -1 +1 @@",
            "-旧",
            "\\ No newline at end of file",
            "+新",
            "\\ No newline at end of file",
            "无法识别行",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ -1 +1 @@"),
            .line(id: 1, kind: .deleted, oldLine: 1, newLine: nil, text: "旧"),
            .noNewlineMarker(id: 2),
            .line(id: 3, kind: .added, oldLine: nil, newLine: 1, text: "新"),
            .noNewlineMarker(id: 4),
            .line(id: 5, kind: .context, oldLine: 2, newLine: 2, text: "无法识别行"),
        ])
    }

    /// hunk 头无法解析时行号为 nil（gutter 留空比误标更糟）；行种类照常。
    func testRowsLeaveLineNumbersBlankWhenHunkHeaderUnparseable() {
        let patch = patchText([
            "diff --git a/f.txt b/f.txt",
            "index 1111111..2222222 100644",
            "--- a/f.txt",
            "+++ b/f.txt",
            "@@ 无法解析 @@",
            " 甲",
            "-乙",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ 无法解析 @@"),
            .line(id: 1, kind: .context, oldLine: nil, newLine: nil, text: "甲"),
            .line(id: 2, kind: .deleted, oldLine: nil, newLine: nil, text: "乙"),
        ])
    }

    /// 纯重命名/模式变更 patch 只有文件头，无差异行（视图据此显示「无文本差异」）。
    func testRowsForHeaderOnlyPatchIsEmpty() {
        let renamePatch = [
            "diff --git a/旧名.txt b/新名.txt",
            "similarity index 100%",
            "rename from 旧名.txt",
            "rename to 新名.txt",
        ].joined(separator: "\n")

        XCTAssertEqual(InlineDiffParser.rows(from: renamePatch), [])
        XCTAssertEqual(InlineDiffParser.rows(from: ""), [])
    }

    /// 大 patch 解析保持完整：一万条删除与一万条新增各占一行，不丢行、不重行。
    func testRowsHandleLargePatchWithoutDroppingLines() {
        var lines = [
            "diff --git a/big.txt b/big.txt",
            "index 1111111..2222222 100644",
            "--- a/big.txt",
            "+++ b/big.txt",
            "@@ -1,10000 +1,10000 @@",
        ]
        for index in 0..<10_000 {
            lines.append("-旧行\(index)")
        }
        for index in 0..<10_000 {
            lines.append("+新行\(index)")
        }

        let rows = InlineDiffParser.rows(from: patchText(lines))

        XCTAssertEqual(rows.count, 20_001)
        XCTAssertEqual(rows.first, .hunkHeader(id: 0, text: "@@ -1,10000 +1,10000 @@"))
        XCTAssertEqual(rows[1], .line(id: 1, kind: .deleted, oldLine: 1, newLine: nil, text: "旧行0"))
        XCTAssertEqual(rows.last, .line(
            id: 20_000,
            kind: .added,
            oldLine: nil,
            newLine: 10_000,
            text: "新行9999"
        ))
    }

    func testHunkTextExtractsEnclosingHunkAcrossMultipleHunks() {
        let patch = patchText([
            "diff --git a/f.txt b/f.txt",
            "index 1111111..2222222 100644",
            "--- a/f.txt",
            "+++ b/f.txt",
            "@@ -1,3 +1,3 @@",
            " 上下文",
            "-旧行",
            "+新行",
            "@@ -10,2 +10,2 @@",
            "-旧尾",
            "\\ No newline at end of file",
            "+新尾",
        ])

        let expectedFirstHunk = [
            "@@ -1,3 +1,3 @@",
            " 上下文",
            "-旧行",
            "+新行",
        ].joined(separator: "\n")
        let expectedSecondHunk = [
            "@@ -10,2 +10,2 @@",
            "-旧尾",
            "\\ No newline at end of file",
            "+新尾",
        ].joined(separator: "\n")

        XCTAssertEqual(InlineDiffParser.hunkText(forRowID: 0, in: patch), expectedFirstHunk)
        XCTAssertEqual(InlineDiffParser.hunkText(forRowID: 2, in: patch), expectedFirstHunk)
        XCTAssertEqual(InlineDiffParser.hunkText(forRowID: 4, in: patch), expectedSecondHunk)
        XCTAssertEqual(InlineDiffParser.hunkText(forRowID: 7, in: patch), expectedSecondHunk)
        XCTAssertNil(InlineDiffParser.hunkText(forRowID: -1, in: patch))
        XCTAssertNil(InlineDiffParser.hunkText(forRowID: 8, in: patch))
    }

    func testHunkTextReturnsNilWhenPatchHasNoHunks() {
        let renamePatch = [
            "diff --git a/旧名.txt b/新名.txt",
            "similarity index 100%",
            "rename from 旧名.txt",
            "rename to 新名.txt",
        ].joined(separator: "\n")

        XCTAssertNil(InlineDiffParser.hunkText(forRowID: 0, in: renamePatch))
        XCTAssertNil(InlineDiffParser.hunkText(forRowID: 0, in: ""))
    }

    @MainActor
    func testDiffTextViewCopyCurrentHunk() {
        let patch = patchText([
            "diff --git a/f.txt b/f.txt",
            "index 1111111..2222222 100644",
            "--- a/f.txt",
            "+++ b/f.txt",
            "@@ -1,2 +1,2 @@",
            "-old1",
            "+new1",
            "@@ -10,2 +10,2 @@",
            "-old2",
            "+new2",
        ])
        let rows = InlineDiffParser.rows(from: patch)
        let palette = InlineDiffPalette(appearanceMode: .light, colorScheme: .light)
        let document = InlineDiffDocument(rows: rows, palette: palette)
        let textView = makeDiffTextView()
        textView.apply(document: document, rawPatchText: patch, palette: palette)

        textView.setSelectedRange(NSRange(location: document.lineRanges[4].location, length: 0))
        textView.copyCurrentHunk(nil)
        XCTAssertEqual(
            NSPasteboard.general.string(forType: .string),
            ["@@ -10,2 +10,2 @@", "-old2", "+new2"].joined(separator: "\n")
        )
    }

    func testRowsParseEditedRenamePatchWithoutFullFileAddition() {
        let patch = patchText([
            "diff --git a/old.txt b/renamed.txt",
            "similarity index 75%",
            "rename from old.txt",
            "rename to renamed.txt",
            "index 1111111..2222222 100644",
            "--- a/old.txt",
            "+++ b/renamed.txt",
            "@@ -1,3 +1,3 @@",
            " keep-first",
            "-mode = strict",
            "+mode = lenient",
            " keep-last",
        ])

        XCTAssertEqual(InlineDiffParser.rows(from: patch), [
            .hunkHeader(id: 0, text: "@@ -1,3 +1,3 @@"),
            .line(id: 1, kind: .context, oldLine: 1, newLine: 1, text: "keep-first"),
            .line(id: 2, kind: .deleted, oldLine: 2, newLine: nil, text: "mode = strict"),
            .line(id: 3, kind: .added, oldLine: nil, newLine: 2, text: "mode = lenient"),
            .line(id: 4, kind: .context, oldLine: 3, newLine: 3, text: "keep-last"),
        ])
    }

    func testPlaceholdersDistinguishEmptyNonMergeCommitFromMergeCommit() {
        let hash = String(repeating: "b", count: 40)
        let emptyCommit = GitCommit(
            hash: hash,
            authorName: "Dimon",
            authorEmail: "dimon@folbi.app",
            authorDate: Date(timeIntervalSince1970: 1_700_000_000),
            subject: "empty",
            parentCount: 1
        )
        let rootCommit = GitCommit(
            hash: hash,
            authorName: "Dimon",
            authorEmail: "dimon@folbi.app",
            authorDate: Date(timeIntervalSince1970: 1_700_000_000),
            subject: "root",
            parentCount: 0
        )
        let mergeCommit = GitCommit(
            hash: hash,
            authorName: "Dimon",
            authorEmail: "dimon@folbi.app",
            authorDate: Date(timeIntervalSince1970: 1_700_000_000),
            subject: "merge",
            parentCount: 2
        )

        let emptyFilesPlaceholder = GitHistoryView.emptyChangedFilesPlaceholder(for: emptyCommit)
        XCTAssertEqual(emptyFilesPlaceholder.message, "此提交无文件变更")
        XCTAssertEqual(emptyFilesPlaceholder.systemImage, "doc.text")

        let rootFilesPlaceholder = GitHistoryView.emptyChangedFilesPlaceholder(for: rootCommit)
        XCTAssertEqual(rootFilesPlaceholder.message, "此提交无文件变更")
        XCTAssertEqual(rootFilesPlaceholder.systemImage, "doc.text")

        let mergeFilesPlaceholder = GitHistoryView.emptyChangedFilesPlaceholder(for: mergeCommit)
        XCTAssertEqual(mergeFilesPlaceholder.message, "合并提交，不展示差异")
        XCTAssertEqual(mergeFilesPlaceholder.systemImage, "arrow.triangle.merge")

        let emptyDiffPlaceholder = GitHistoryView.unselectedFileDiffPlaceholder(
            patchResult: .emptyCommit,
            isLoadingChangedFiles: false
        )
        XCTAssertEqual(emptyDiffPlaceholder.message, "此提交无文件变更")
        XCTAssertEqual(emptyDiffPlaceholder.systemImage, "doc.text")

        let mergeDiffPlaceholder = GitHistoryView.unselectedFileDiffPlaceholder(
            patchResult: .mergeCommit,
            isLoadingChangedFiles: false
        )
        XCTAssertEqual(mergeDiffPlaceholder.message, "合并提交，不展示差异")
        XCTAssertEqual(mergeDiffPlaceholder.systemImage, "arrow.triangle.merge")

        let loadingDiffPlaceholder = GitHistoryView.unselectedFileDiffPlaceholder(
            patchResult: .emptyCommit,
            isLoadingChangedFiles: true
        )
        XCTAssertEqual(loadingDiffPlaceholder.message, "选中文件后显示")
        XCTAssertEqual(loadingDiffPlaceholder.systemImage, "doc.text")

        XCTAssertEqual(GitHistoryView.lossyUTF8NoticeMessage, "检测到非 UTF-8 字节，已按容错模式显示。")
    }

    private func patchText(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + "\n"
    }
}

/// 三栏列表选中绑定的行为测试（#47）：List 原生选中（点选/方向键）经绑定转发给 GitHistoryModel。
/// 临时仓库 fixture 归 repo://FolbiTests/GitTestSupport.swift。
@MainActor
final class GitHistoryViewSelectionTests: XCTestCase {
    /// 提交绑定：写入 hash 选中该提交并加载变更文件；写入 nil 或列表中不存在的 hash 取消选中并清空。
    func testCommitSelectionBindingDrivesModelSelection() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "note.txt", subject: "second", in: repository)

        let model = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
        model.enterHistory()
        await model.waitForPendingTasks()
        let binding = GitHistoryView.commitSelectionBinding(model: model)
        XCTAssertNil(binding.wrappedValue)

        let second = try XCTUnwrap(model.commits.first { $0.subject == "second" })
        binding.wrappedValue = second.hash
        await model.waitForPendingTasks()
        XCTAssertEqual(model.selectedCommit, second)
        XCTAssertEqual(model.changedFiles.map(\.path), ["note.txt"])

        // 列表翻页重置等场景可能写入已不在列表中的 hash：按取消选中处理，不崩溃、不滞留旧选中。
        binding.wrappedValue = "0" + String(repeating: "0", count: 39)
        XCTAssertNil(model.selectedCommit)
        XCTAssertEqual(model.changedFiles, [])

        binding.wrappedValue = second.hash
        await model.waitForPendingTasks()
        binding.wrappedValue = nil
        XCTAssertNil(model.selectedCommit)
        XCTAssertEqual(model.changedFiles, [])
    }

    /// 文件绑定：写入 path 选中该文件并加载其 patch；写入 nil 清空选中与 patch。
    func testFileSelectionBindingDrivesModelSelection() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try GitTestSupport.commitText("one\n", path: "note.txt", subject: "first", in: repository)
        try GitTestSupport.commitText("two\n", path: "other.txt", subject: "second", in: repository)

        let model = try XCTUnwrap(await GitHistoryModel(rootFolderURL: repository))
        model.enterHistory()
        await model.waitForPendingTasks()
        model.selectCommit(try XCTUnwrap(model.commits.first { $0.subject == "second" }))
        await model.waitForPendingTasks()
        let binding = GitHistoryView.fileSelectionBinding(model: model)
        XCTAssertNil(binding.wrappedValue)

        binding.wrappedValue = "other.txt"
        await model.waitForPendingTasks()
        XCTAssertEqual(model.selectedFile?.path, "other.txt")
        guard case .content = model.patchResult else {
            return XCTFail("选中文件应加载该文件 patch")
        }

        binding.wrappedValue = nil
        XCTAssertNil(model.selectedFile)
        XCTAssertNil(model.patchResult)
    }

    func testResignEditorFocusClearsWindowFirstResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertTrue(window.firstResponder === textView)

        ContentView.resignEditorFocus(in: window)
        XCTAssertTrue(window.firstResponder !== textView)
    }

    func testEnteringHistoryResignsFirstResponderAndBlocksHiddenEditorEdits() async throws {
        let repository = try GitTestSupport.makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let original = "initial\n"
        try GitTestSupport.commitText(original, path: "note.txt", subject: "first", in: repository)
        let file = repository.appendingPathComponent("note.txt")

        let suiteName = "GitHistoryViewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = WorkspaceModel(recentFoldersStore: RecentFoldersStore(userDefaults: defaults))
        let openedRoot = await model.openRootFolder(repository, presentsError: false)
        XCTAssertTrue(openedRoot)
        await model.waitForGitHistoryRefresh()
        XCTAssertNotNil(model.gitHistory)
        let openedDocument = await model.openDocument(at: file)
        XCTAssertTrue(openedDocument)

        let toggleHistory = PassthroughSubject<Void, Never>()
        weak var hostWindow: NSWindow?
        let window = NSWindow(
            contentViewController: NSHostingController(
                rootView: ContentView(
                    model: model,
                    historyToggle: toggleHistory.eraseToAnyPublisher(),
                    focusWindow: { hostWindow }
                )
            )
        )
        hostWindow = window
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 900, height: 650))
        window.orderFront(nil)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let editor = try XCTUnwrap(findEditor(in: contentView))
        let input = try XCTUnwrap(editor as? NSTextInputClient)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)

        toggleHistory.send()
        let focusResigned = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in window.firstResponder !== editor },
            object: nil
        )
        await fulfillment(of: [focusResigned], timeout: 2)
        try await Task.sleep(for: .milliseconds(50))
        contentView.layoutSubtreeIfNeeded()

        let selection = NSRange(location: NSNotFound, length: 0)
        input.insertText("hidden-edit", replacementRange: selection)
        let unexpectedEdit = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                model.text != original
                    || model.isDirty
                    || (try? String(contentsOf: file, encoding: .utf8)) != original
            },
            object: nil
        )
        unexpectedEdit.isInverted = true
        await fulfillment(of: [unexpectedEdit], timeout: 0.9)
        XCTAssertEqual(model.text, original)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)

        toggleHistory.send()
        try await Task.sleep(for: .milliseconds(50))
        contentView.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setAccessibilitySelectedTextRange(NSRange(location: original.utf16.count, length: 0))
        input.insertText("after", replacementRange: selection)
        let restoredEdit = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in model.text == "initial\nafter" },
            object: nil
        )
        await fulfillment(of: [restoredEdit], timeout: 2)
    }

    private func findEditor(in view: NSView) -> NSView? {
        if view is NSTextInputClient, view.accessibilityRole() == .textArea { return view }
        for subview in view.subviews {
            if let editor = findEditor(in: subview) { return editor }
        }
        return nil
    }
}
