import AppKit
import MarkdownUI
import SwiftUI

/// Markdown 预览的图片加载（#16）。
///
/// MarkdownUI 先用 imageBaseURL（= 当前文档 URL，见 MarkdownPreviewView）把相对图片路径
/// 解析成绝对 file URL，再交给本 provider（2.4.1 ImageView.swift 源码实证）：
/// - 本地 file URL：回传 absoluteString 给 ImagePathResolver（#13）重走完整校验——词法
///   边界、symlink、存在性与可读性，`../` 逃逸根文件夹 fail closed；缺失、不可读、解码
///   失败与本地 SVG（可渲染性 Unknown，ticket 裁决按占位处理）统一走占位视图，不崩溃。
/// - 远程 http(s)：委托 MarkdownUI 默认网络加载（DefaultImageProvider），零额外代码。
/// - 其他 scheme：不进入网络加载，fail closed 走占位视图。
struct PreviewImageProvider: ImageProvider {
    /// 解析基准与边界：当前文档与根文件夹。预览只在两者俱在时可达；
    /// 缺上下文时到达本 provider 的显式 file URL 仍 fail closed 走占位
    /// （相对引用无基准 URL 时在 MarkdownUI 侧已无法解析为 file URL）。
    let documentURL: URL?
    let rootURL: URL?
    let cache: PreviewImageCache
    let maxPixelSize: Int

    init(
        documentURL: URL?,
        rootURL: URL?,
        cache: PreviewImageCache = PreviewImageCache(),
        maxPixelSize: Int = PreviewImageProvider.defaultMaxPixelSize
    ) {
        self.documentURL = documentURL
        self.rootURL = rootURL
        self.cache = cache
        self.maxPixelSize = max(1, maxPixelSize)
    }

    func makeImage(url: URL?) -> some View {
        switch Self.route(url: url, documentURL: documentURL, rootURL: rootURL) {
        case .localCandidate(let fileCandidateURL, let documentURL, let rootURL):
            return AnyView(
                AsyncLocalImageView(
                    url: fileCandidateURL,
                    documentURL: documentURL,
                    rootURL: rootURL,
                    maxPixelSize: maxPixelSize,
                    cache: cache
                )
            )
        case .remote(let remoteURL):
            return AnyView(DefaultImageProvider.default.makeImage(url: remoteURL))
        case .placeholder(let name):
            return AnyView(Self.placeholder(name: name))
        }
    }

    enum ImageRoute: Equatable {
        case localCandidate(url: URL, documentURL: URL, rootURL: URL)
        case remote(URL)
        case placeholder(name: String?)
    }

    static func route(
        url: URL?,
        documentURL: URL?,
        rootURL: URL?
    ) -> ImageRoute {
        guard let url else { return .placeholder(name: nil) }
        let name = url.lastPathComponent
        guard url.isFileURL else {
            switch url.scheme?.lowercased() {
            case "http", "https":
                return .remote(url)
            default:
                return .placeholder(name: name)
            }
        }
        guard let documentURL, let rootURL else { return .placeholder(name: name) }
        if url.pathExtension.lowercased() == "svg" {
            return .placeholder(name: name)
        }
        return .localCandidate(url: url, documentURL: documentURL, rootURL: rootURL)
    }

    static func loadAsync(
        url: URL?,
        documentURL: URL?,
        rootURL: URL?,
        maxPixelSize: Int = defaultMaxPixelSize,
        cache: PreviewImageCache
    ) async -> ImageLoad {
        switch route(url: url, documentURL: documentURL, rootURL: rootURL) {
        case .localCandidate(let fileCandidateURL, let documentURL, let rootURL):
            return await loadLocalAsync(
                url: fileCandidateURL,
                documentURL: documentURL,
                rootURL: rootURL,
                maxPixelSize: maxPixelSize,
                cache: cache
            )
        case .remote(let remoteURL):
            return .remote(remoteURL)
        case .placeholder(let name):
            return .placeholder(name: name)
        }
    }

    static func loadLocalAsync(
        url: URL,
        documentURL: URL,
        rootURL: URL,
        maxPixelSize: Int = defaultMaxPixelSize,
        cache: PreviewImageCache
    ) async -> ImageLoad {
        if Task.isCancelled {
            return .placeholder(name: url.lastPathComponent)
        }
        let clampedMaxPixelSize = max(1, maxPixelSize)
        let worker = Task.detached(priority: .userInitiated) { () -> ImageLoad in
            loadLocalSynchronously(
                url: url,
                documentURL: documentURL,
                rootURL: rootURL,
                maxPixelSize: clampedMaxPixelSize,
                cache: cache
            )
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func loadLocalSynchronously(
        url: URL,
        documentURL: URL,
        rootURL: URL,
        maxPixelSize: Int,
        cache: PreviewImageCache
    ) -> ImageLoad {
        let name = url.lastPathComponent
        guard !Task.isCancelled else { return .placeholder(name: name) }
        guard url.pathExtension.lowercased() != "svg" else { return .placeholder(name: name) }
        guard case .loadable(let fileURL) = ImagePathResolver.resolve(
            url.absoluteString,
            documentURL: documentURL,
            rootURL: rootURL
        ) else {
            return .placeholder(name: name)
        }
        guard !Task.isCancelled else { return .placeholder(name: name) }

        let modificationDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let cacheKey = PreviewImageCache.cacheKey(
            url: fileURL,
            modificationDate: modificationDate,
            maxPixelSize: maxPixelSize
        )
        if let cached = cache.image(forKey: cacheKey), cached.isValid {
            return .local(cached)
        }

        guard !Task.isCancelled else { return .placeholder(name: name) }
        guard case .displayable(let source, _, _) = ImageOpenPolicy.inspect(fileURL) else {
            return .placeholder(name: name)
        }
        guard !Task.isCancelled else { return .placeholder(name: name) }
        guard let (image, pixelSize) = ImagePanel.downsample(source: source, maxPixelSize: max(1, maxPixelSize)),
              image.isValid
        else {
            return .placeholder(name: name)
        }
        guard !Task.isCancelled else { return .placeholder(name: name) }

        let cost = max(1, Int(pixelSize.width.rounded(.up)) * Int(pixelSize.height.rounded(.up)) * 4)
        cache.insert(image, forKey: cacheKey, cost: cost)
        return .local(image)
    }

    /// 加载分支：判定与视图构建分离，供单元测试直验。
    enum ImageLoad {
        /// 根文件夹边界内、存在可读且可解码的本地图片。
        case local(NSImage)
        /// 远程 http(s) URL，交 MarkdownUI 默认网络加载。
        case remote(URL)
        /// 占位：URL 为空、scheme 不支持、越界、缺失、不可读、解码失败或本地 SVG。
        case placeholder(name: String?)
    }

    static let defaultMaxPixelSize = 2048

    /// 判定一个图片 URL 走哪个分支。纯逻辑（磁盘只读），视图与网络都不参与。
    static func classify(
        url: URL?,
        documentURL: URL?,
        rootURL: URL?,
        maxPixelSize: Int = defaultMaxPixelSize
    ) -> ImageLoad {
        guard let url else { return .placeholder(name: nil) }
        let name = url.lastPathComponent
        guard url.isFileURL else {
            switch url.scheme?.lowercased() {
            case "http", "https":
                return .remote(url)
            default:
                return .placeholder(name: name)
            }
        }
        guard let documentURL, let rootURL else { return .placeholder(name: name) }
        // absoluteString 原样回传：解析器的 URL(string:relativeTo:) 对绝对 URL 串原样还原，
        // 边界与存在性规则只在解析器一处定义，这里不复制。
        guard case .loadable(let fileURL) = ImagePathResolver.resolve(
            url.absoluteString,
            documentURL: documentURL,
            rootURL: rootURL
        ) else {
            return .placeholder(name: name)
        }
        guard case .displayable(let source, _, _) = ImageOpenPolicy.inspect(fileURL) else {
            return .placeholder(name: name)
        }
        // 解码失败（损坏文件、零 representation）同样占位，不崩溃。
        guard let (image, _) = ImagePanel.downsample(source: source, maxPixelSize: max(1, maxPixelSize)),
              image.isValid
        else {
            return .placeholder(name: name)
        }
        return .local(image)
    }

    /// 占位视图：给出文件名，用户据此修正路径或补齐文件（自然恢复动作）。
    fileprivate static func placeholder(name: String?) -> some View {
        Label {
            Text(name.map { "图片不可用：\($0)" } ?? "图片不可用")
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(systemName: "photo")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

final class PreviewImageCache: @unchecked Sendable {
    static let defaultTotalCostLimit = 64 * 1024 * 1024
    static let defaultCountLimit = 64

    private let storage = NSCache<NSString, NSImage>()

    var totalCostLimit: Int {
        storage.totalCostLimit
    }

    var countLimit: Int {
        storage.countLimit
    }

    init(
        totalCostLimit: Int = defaultTotalCostLimit,
        countLimit: Int = defaultCountLimit
    ) {
        storage.totalCostLimit = max(1, totalCostLimit)
        storage.countLimit = max(1, countLimit)
    }

    static func cacheKey(url: URL, modificationDate: Date?, maxPixelSize: Int) -> String {
        let stamp = modificationDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        return "\(url.standardizedFileURL.path)|\(stamp)|\(maxPixelSize)"
    }

    func image(forKey key: String) -> NSImage? {
        storage.object(forKey: key as NSString)
    }

    func insert(_ image: NSImage, forKey key: String, cost: Int) {
        storage.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    func removeAll() {
        storage.removeAllObjects()
    }
}

struct AsyncLocalImageView: View {
    private enum Phase {
        case loading
        case loaded(NSImage)
        case failed(name: String?)
    }

    private struct TaskKey: Equatable {
        let url: URL
        let documentURL: URL
        let rootURL: URL
        let maxPixelSize: Int
    }

    let url: URL
    let documentURL: URL
    let rootURL: URL
    let maxPixelSize: Int
    let cache: PreviewImageCache

    @State private var phase: Phase = .loading

    var body: some View {
        Group {
            switch phase {
            case .loading:
                Color.clear
                    .frame(minHeight: 1)
            case .loaded(let image):
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            case .failed(let name):
                PreviewImageProvider.placeholder(name: name)
            }
        }
        .task(id: TaskKey(
            url: url,
            documentURL: documentURL,
            rootURL: rootURL,
            maxPixelSize: maxPixelSize
        )) {
            phase = .loading
            let result = await PreviewImageProvider.loadLocalAsync(
                url: url,
                documentURL: documentURL,
                rootURL: rootURL,
                maxPixelSize: maxPixelSize,
                cache: cache
            )
            guard !Task.isCancelled else { return }
            switch result {
            case .local(let image):
                phase = .loaded(image)
            case .remote, .placeholder:
                phase = .failed(name: url.lastPathComponent)
            }
        }
    }
}
