import CodeEditLanguages
import Combine
import Foundation
import MarkdownUI
import SwiftUI

/// 「切换预览」菜单命令的投递通道：菜单在 App 层，预览开关是 ContentView 的
/// 视图层状态，菜单命令经通知转达，状态仍只有 ContentView 一个 owner。
extension Notification.Name {
    static let toggleMarkdownPreview = Notification.Name("FolbiToggleMarkdownPreview")
}

/// 「是否可预览」判定谓词（spec #10 §1）：复用编辑器语言检测，认 6 个 Markdown
/// 扩展名（md/mkd/mkdn/mdwn/mdown/markdown，小写不敏感），无扩展名文件不启用。
/// 工具栏按钮与 View 菜单「切换预览」共用此判定决定显隐。
enum MarkdownPreviewability {
    static func isPreviewable(documentURL: URL?) -> Bool {
        guard let documentURL else { return false }
        return CodeLanguage.detectLanguageFrom(url: documentURL) == .markdown
    }
}

/// Markdown 预览：编辑缓冲区（含未保存修改）的只读渲染投影，所见即所得。
/// 分块懒渲染（#15）：进入预览时用 FenceAwareChunker 把全文切成约 8 KiB 的块，
/// 切分放后台线程（#8 实测 5 MiB 约 102 ms）；每块一个 MarkdownUI 视图入
/// LazyVStack，首帧只构建可视区块，各块的解析与视图构建随滚动惰性执行，
/// 首帧与文档大小解耦（#8 实测恒为约 0.17–0.27 s）。
/// 渲染时机不变：进入时渲染一次，之后不随事件重渲染，仅外部修改触发的
/// 缓冲区重载会重新渲染。
///
/// 已接受 trade-off（spec #10 用户裁决，属预期行为不修）：滚动逐块构建
/// （每个 8 KiB 混合块约 250 ms 主线程占用，快速滚动可能顿挫）；文本选择
/// 以块为单位、跨块选择断裂；块缝处段间距与全量渲染有细微差异；松散列表
/// 可能在空行处分为两个列表（有序列表编号由 cmark 按块首数字起始，保真）。
///
/// 图片（#16）：imageBaseURL = 当前文档 URL，相对路径按文档所在目录解析；
/// 加载走 PreviewImageProvider——本地限根文件夹边界内（fail closed 占位），
/// 远程 http(s) 由 MarkdownUI 默认网络加载；相对文件链接不做 app 内跳转（死点击已知）。
struct MarkdownRenderChunk: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String

    init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }
}

enum MarkdownChunkReconciler {
    static func reconcile(
        previous: [MarkdownRenderChunk],
        nextTexts: [String],
        idGenerator: () -> UUID = UUID.init
    ) -> [MarkdownRenderChunk] {
        guard !nextTexts.isEmpty else { return [] }
        guard !previous.isEmpty else {
            return nextTexts.map { MarkdownRenderChunk(id: idGenerator(), text: $0) }
        }

        let minCount = min(previous.count, nextTexts.count)
        var prefixCount = 0
        while prefixCount < minCount && previous[prefixCount].text == nextTexts[prefixCount] {
            prefixCount += 1
        }

        let maxSuffixCount = min(previous.count - prefixCount, nextTexts.count - prefixCount)
        var suffixCount = 0
        while suffixCount < maxSuffixCount
            && previous[previous.count - 1 - suffixCount].text == nextTexts[nextTexts.count - 1 - suffixCount]
        {
            suffixCount += 1
        }

        var result: [MarkdownRenderChunk] = []
        result.reserveCapacity(nextTexts.count)

        if prefixCount > 0 {
            result.append(contentsOf: previous[0..<prefixCount])
        }

        let oldInnerEnd = previous.count - suffixCount
        let newInnerEnd = nextTexts.count - suffixCount

        if prefixCount < newInnerEnd {
            var reusableIDsByText: [String: [UUID]] = [:]
            if prefixCount < oldInnerEnd {
                reusableIDsByText.reserveCapacity(oldInnerEnd - prefixCount)
                for chunk in previous[prefixCount..<oldInnerEnd] {
                    reusableIDsByText[chunk.text, default: []].append(chunk.id)
                }
            }

            var cursorsByText: [String: Int] = [:]
            cursorsByText.reserveCapacity(reusableIDsByText.count)

            for text in nextTexts[prefixCount..<newInnerEnd] {
                if let ids = reusableIDsByText[text] {
                    let cursor = cursorsByText[text, default: 0]
                    if cursor < ids.count {
                        cursorsByText[text] = cursor + 1
                        result.append(MarkdownRenderChunk(id: ids[cursor], text: text))
                        continue
                    }
                }
                result.append(MarkdownRenderChunk(id: idGenerator(), text: text))
            }
        }

        if suffixCount > 0 {
            result.append(contentsOf: previous[oldInnerEnd..<previous.count])
        }

        return result
    }
}

@MainActor
final class LiveMarkdownPreviewController: ObservableObject {
    static let defaultDebounceDuration: Duration = .milliseconds(180)

    @Published private(set) var renderedText: String

    private var subscribedTabID: UUID?
    private var subscribedDocumentURL: URL?
    private var textCancellable: AnyCancellable?
    private var debounceTask: Task<Void, Never>?
    private let debounceDuration: Duration
    private let onDeliver: ((String) -> Void)?

    init(
        initialText: String = "",
        debounceDuration: Duration = defaultDebounceDuration,
        onDeliver: ((String) -> Void)? = nil
    ) {
        self.renderedText = initialText
        self.debounceDuration = debounceDuration
        self.onDeliver = onDeliver
    }

    func bind(tab: WorkspaceTab, documentURL: URL) {
        guard subscribedTabID != tab.id || subscribedDocumentURL != documentURL else {
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        textCancellable?.cancel()

        subscribedTabID = tab.id
        subscribedDocumentURL = documentURL

        let immediateText = tab.text
        renderedText = immediateText
        onDeliver?(immediateText)

        textCancellable = tab.$text
            .dropFirst()
            .sink { [weak self] updatedText in
                self?.scheduleDebouncedUpdate(updatedText)
            }
    }

    func cancel() {
        debounceTask?.cancel()
        debounceTask = nil
        textCancellable?.cancel()
        textCancellable = nil
        subscribedTabID = nil
        subscribedDocumentURL = nil
    }

    func waitForPendingDebounce() async {
        await debounceTask?.value
    }

    private func scheduleDebouncedUpdate(_ updatedText: String) {
        debounceTask?.cancel()
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.renderedText = updatedText
            self.debounceTask = nil
            self.onDeliver?(updatedText)
        }
    }
}

@MainActor
final class MarkdownPreviewRenderer: ObservableObject {
    @Published private(set) var chunks: [MarkdownRenderChunk]?
    let imageCache: PreviewImageCache

    private var renderSequence = 0
    private var renderTask: Task<Void, Never>?
    private var currentDocumentURL: URL?
    private var currentRootURL: URL?
    private let chunker: @Sendable (String) -> [String]

    init(
        imageCache: PreviewImageCache = PreviewImageCache(),
        chunker: @escaping @Sendable (String) -> [String] = { FenceAwareChunker.split($0) }
    ) {
        self.imageCache = imageCache
        self.chunker = chunker
    }

    func updateContext(documentURL: URL, rootURL: URL?) {
        let hasPreviousContext = currentDocumentURL != nil
        let contextChanged = hasPreviousContext
            && (currentDocumentURL != documentURL || currentRootURL != rootURL)
        currentDocumentURL = documentURL
        currentRootURL = rootURL
        if contextChanged {
            imageCache.removeAll()
        }
    }

    func render(text: String) {
        renderTask?.cancel()
        renderSequence &+= 1
        let sequence = renderSequence
        let chunker = self.chunker
        renderTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                chunker(text)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, sequence == self.renderSequence else {
                return
            }
            self.chunks = MarkdownChunkReconciler.reconcile(
                previous: self.chunks ?? [],
                nextTexts: result
            )
            self.renderTask = nil
        }
    }

    func cancelAndClearCache() {
        renderTask?.cancel()
        renderTask = nil
        renderSequence &+= 1
        imageCache.removeAll()
    }

    func waitForCurrentRender() async {
        await renderTask?.value
    }
}

struct MarkdownChunkRowView: View, Equatable {
    let text: String
    let themeTokens: SurfaceTheme.MarkdownTokens
    let documentURL: URL
    let rootURL: URL?
    let allowRemoteImages: Bool
    let imageCache: PreviewImageCache

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.themeTokens == rhs.themeTokens
            && lhs.documentURL == rhs.documentURL
            && lhs.rootURL == rhs.rootURL
            && lhs.allowRemoteImages == rhs.allowRemoteImages
            && lhs.imageCache === rhs.imageCache
    }

    var body: some View {
        Markdown(text, imageBaseURL: documentURL)
            .markdownTheme(Theme.surface(themeTokens))
            .markdownImageProvider(
                PreviewImageProvider(
                    documentURL: documentURL,
                    rootURL: rootURL,
                    allowRemoteImages: allowRemoteImages,
                    cache: imageCache
                )
            )
            .markdownTextStyle {
                BackgroundColor(nil)
            }
            .textSelection(.enabled)
            .padding(.horizontal)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MarkdownPreviewView: View {
    /// 内容源 = 编辑缓冲区文本。
    let text: String
    /// 图片解析基准（#16）：相对路径以其所在目录为基准（GitHub 惯例）。
    let documentURL: URL
    /// 图片加载边界（#16）：本地图片只加载根文件夹内的文件。
    let rootURL: URL?

    @Environment(\.surfaceTheme) private var surfaceTheme
    @StateObject private var renderer = MarkdownPreviewRenderer()
    @State private var allowRemoteImages = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Toggle("加载远程图片", isOn: $allowRemoteImages)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.secondaryText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(surfaceTheme.headerSurface)

            Divider()
                .overlay(surfaceTheme.divider)

            ScrollView {
                if let chunks = renderer.chunks {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(chunks) { chunk in
                            MarkdownChunkRowView(
                                text: chunk.text,
                                themeTokens: surfaceTheme.markdown,
                                documentURL: documentURL,
                                rootURL: rootURL,
                                allowRemoteImages: allowRemoteImages,
                                imageCache: renderer.imageCache
                            )
                            .equatable()
                        }
                    }
                    .padding(.vertical)
                }
            }
        }
        .background(surfaceTheme.markdown.background)
        .onAppear {
            renderer.updateContext(documentURL: documentURL, rootURL: rootURL)
            renderer.render(text: text)
        }
        .onChange(of: text) { newText in
            renderer.render(text: newText)
        }
        .onChange(of: documentURL) { newDocumentURL in
            allowRemoteImages = false
            renderer.updateContext(documentURL: newDocumentURL, rootURL: rootURL)
        }
        .onChange(of: rootURL) { newRootURL in
            renderer.updateContext(documentURL: documentURL, rootURL: newRootURL)
        }
        .onDisappear {
            renderer.cancelAndClearCache()
        }
    }
}

private extension Theme {
    static func surface(_ tokens: SurfaceTheme.MarkdownTokens) -> Theme {
        Theme.gitHub
            .text {
                ForegroundColor(tokens.text)
                BackgroundColor(nil)
                FontSize(16)
            }
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.85))
                ForegroundColor(tokens.heading)
                BackgroundColor(tokens.inlineCodeFill)
            }
            .link {
                ForegroundColor(tokens.link)
            }
            .heading1 { configuration in
                VStack(alignment: .leading, spacing: 0) {
                    configuration.label
                        .relativePadding(.bottom, length: .em(0.3))
                        .relativeLineSpacing(.em(0.125))
                        .markdownMargin(top: 24, bottom: 16)
                        .markdownTextStyle {
                            FontWeight(.semibold)
                            FontSize(.em(2))
                            ForegroundColor(tokens.heading)
                        }
                    Divider().overlay(tokens.thematicBreak)
                }
            }
            .heading2 { configuration in
                VStack(alignment: .leading, spacing: 0) {
                    configuration.label
                        .relativePadding(.bottom, length: .em(0.3))
                        .relativeLineSpacing(.em(0.125))
                        .markdownMargin(top: 24, bottom: 16)
                        .markdownTextStyle {
                            FontWeight(.semibold)
                            FontSize(.em(1.5))
                            ForegroundColor(tokens.heading)
                        }
                    Divider().overlay(tokens.thematicBreak)
                }
            }
            .heading3 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.125))
                    .markdownMargin(top: 24, bottom: 16)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(.em(1.25))
                        ForegroundColor(tokens.heading)
                    }
            }
            .heading4 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.125))
                    .markdownMargin(top: 24, bottom: 16)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(.em(1))
                        ForegroundColor(tokens.heading)
                    }
            }
            .heading5 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.125))
                    .markdownMargin(top: 24, bottom: 16)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(.em(0.875))
                        ForegroundColor(tokens.heading)
                    }
            }
            .heading6 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.125))
                    .markdownMargin(top: 24, bottom: 16)
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(.em(0.85))
                        ForegroundColor(tokens.secondaryText)
                    }
            }
            .blockquote { configuration in
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(tokens.blockquoteBorder)
                        .relativeFrame(width: .em(0.2))
                    configuration.label
                        .markdownTextStyle { ForegroundColor(tokens.secondaryText) }
                        .relativePadding(.horizontal, length: .em(1))
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .codeBlock { configuration in
                ScrollView(.horizontal) {
                    configuration.label
                        .fixedSize(horizontal: false, vertical: true)
                        .relativeLineSpacing(.em(0.225))
                        .markdownTextStyle {
                            FontFamilyVariant(.monospaced)
                            FontSize(.em(0.85))
                            ForegroundColor(tokens.text)
                        }
                        .padding(16)
                }
                .background(tokens.codeBlockFill)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .markdownMargin(top: 0, bottom: 16)
            }
            .table { configuration in
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .markdownTableBorderStyle(.init(color: tokens.tableBorder))
                    .markdownTableBackgroundStyle(
                        .alternatingRows(tokens.tablePrimaryRow, tokens.tableAlternateRow)
                    )
                    .markdownMargin(top: 0, bottom: 16)
            }
            .tableCell { configuration in
                configuration.label
                    .markdownTextStyle {
                        if configuration.row == 0 {
                            FontWeight(.semibold)
                            ForegroundColor(tokens.heading)
                        }
                        BackgroundColor(nil)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 13)
                    .relativeLineSpacing(.em(0.25))
            }
            .thematicBreak {
                Divider()
                    .relativeFrame(height: .em(0.25))
                    .overlay(tokens.thematicBreak)
                    .markdownMargin(top: 24, bottom: 24)
            }
    }
}
