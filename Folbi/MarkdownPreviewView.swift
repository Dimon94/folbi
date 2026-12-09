import CodeEditLanguages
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
struct MarkdownPreviewView: View {
    private struct RenderChunk: Identifiable {
        let id: UUID
        let text: String
    }

    /// 内容源 = 编辑缓冲区文本。
    let text: String
    /// 图片解析基准（#16）：相对路径以其所在目录为基准（GitHub 惯例）。
    let documentURL: URL
    /// 图片加载边界（#16）：本地图片只加载根文件夹内的文件。
    let rootURL: URL?

    @Environment(\.surfaceTheme) private var surfaceTheme
    @State private var chunks: [RenderChunk]?
    /// 渲染序号：切分在后台线程，外部修改连发时晚到的旧结果不得覆盖新结果。
    /// 读写在主线程，经 @State 存储，跨任务捕获比较的是最新值。
    @State private var renderSequence = 0
    @State private var allowRemoteImages = false
    @State private var imageCache = PreviewImageCache()

    var body: some View {
        let markdownTheme = Theme.surface(surfaceTheme.markdown)
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Toggle("加载远程图片", isOn: $allowRemoteImages)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .foregroundStyle(surfaceTheme.markdown.secondaryText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(surfaceTheme.isBrandSkin ? surfaceTheme.layeredSurface : Color.clear)

            Divider()
                .overlay(surfaceTheme.isBrandSkin ? surfaceTheme.divider : Color.clear)

            ScrollView {
                if let chunks {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(chunks) { chunk in
                            Markdown(chunk.text, imageBaseURL: documentURL)
                                .markdownTheme(markdownTheme)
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
                    .padding(.vertical)
                }
            }
        }
        .background(surfaceTheme.markdown.background)
        .onAppear(perform: startRender)
        .onChange(of: text) { _ in startRender() }
        .onChange(of: documentURL) { _ in allowRemoteImages = false }
    }

    /// 启动一次渲染流程：全文切分放后台线程，块结果回主线程一次性换上；
    /// 块的 Markdown 解析在各块视图首次构建时懒执行（Markdown(String) init 内解析）。
    /// 被取代的旧任务不取消（单次切分 ≤ 约 102 ms、成本低），跑完即被序号守卫丢弃。
    private func startRender() {
        imageCache.removeAll()
        renderSequence += 1
        let sequence = renderSequence
        let source = text
        Task.detached(priority: .userInitiated) {
            let result = FenceAwareChunker.split(source)
            await MainActor.run {
                guard sequence == renderSequence else { return }
                chunks = result.map { RenderChunk(id: UUID(), text: $0) }
            }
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
