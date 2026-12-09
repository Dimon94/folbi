import AppKit
import Darwin
import Foundation
import MarkdownUI
import SwiftUI

/// Markdown 预览的图片加载（#16）。
///
/// MarkdownUI 先用 imageBaseURL（= 当前文档 URL，见 MarkdownPreviewView）把相对图片路径
/// 解析成绝对 file URL，再交给本 provider（2.4.1 ImageView.swift 源码实证）：
/// - 本地 file URL：回传 absoluteString 给 ImagePathResolver（#13）重走完整校验——词法
///   边界、symlink、存在性与可读性，`../` 逃逸根文件夹 fail closed；缺失、不可读、解码
///   失败与本地 SVG（可渲染性 Unknown，ticket 裁决按占位处理）统一走占位视图，不崩溃。
/// - 其他 scheme：不进入网络加载，fail closed 走占位视图。
struct PreviewImageProvider: ImageProvider {
    /// 解析基准与边界：当前文档与根文件夹。预览只在两者俱在时可达；
    /// 缺上下文时到达本 provider 的显式 file URL 仍 fail closed 走占位
    /// （相对引用无基准 URL 时在 MarkdownUI 侧已无法解析为 file URL）。
    let documentURL: URL?
    let rootURL: URL?
    var allowRemoteImages: Bool = false

    func makeImage(url: URL?) -> some View {
        switch Self.classify(
            url: url,
            documentURL: documentURL,
            rootURL: rootURL,
            allowRemoteImages: allowRemoteImages
        ) {
        case .local(let image):
            return AnyView(
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    // 上限取自然尺寸：小图不被放大，大图随预览宽度收缩。
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            )
        case .remote(let remoteURL):
            return AnyView(RemotePreviewImage(url: remoteURL))
        case .placeholder(let name):
            return AnyView(Self.placeholder(name: name))
        }
    }

    /// 加载分支：判定与视图构建分离，供单元测试直验。
    enum ImageLoad {
        /// 根文件夹边界内、存在可读且可解码的本地图片。
        case local(NSImage)
        case remote(URL)
        /// 占位：URL 为空、scheme 不支持、越界、缺失、不可读、解码失败或本地 SVG。
        case placeholder(name: String?)
    }

    /// 判定一个图片 URL 走哪个分支。纯逻辑（磁盘只读），视图与网络都不参与。
    static func classify(
        url: URL?,
        documentURL: URL?,
        rootURL: URL?,
        allowRemoteImages: Bool = false
    ) -> ImageLoad {
        guard let url else { return .placeholder(name: nil) }
        let name = url.lastPathComponent
        guard url.isFileURL else {
            guard allowRemoteImages,
                  let validatedURL = HardenedRemoteImageLoader.validateRemoteURL(url)
            else {
                return .placeholder(name: name)
            }
            return .remote(validatedURL)
        }
        guard let documentURL, let rootURL else { return .placeholder(name: name) }
        // 本地 SVG 可渲染性 Unknown（ticket #16 推断不支持）：按缺失/不可读走占位分支。
        guard url.pathExtension.lowercased() != "svg" else { return .placeholder(name: name) }
        // absoluteString 原样回传：解析器的 URL(string:relativeTo:) 对绝对 URL 串原样还原，
        // 边界与存在性规则只在解析器一处定义，这里不复制。
        guard case .loadable(let fileURL) = ImagePathResolver.resolve(
            url.absoluteString,
            documentURL: documentURL,
            rootURL: rootURL
        ) else {
            return .placeholder(name: name)
        }
        // 解码失败（损坏文件、零 representation）同样占位，不崩溃。
        guard let image = NSImage(contentsOf: fileURL), image.isValid else {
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

private struct RemotePreviewImage: View {
    let url: URL
    @State private var phase: Phase = .loading

    private enum Phase {
        case loading
        case loaded(NSImage)
        case failed
    }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, 6)
            case .loaded(let image):
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            case .failed:
                PreviewImageProvider.placeholder(name: url.lastPathComponent)
            }
        }
        .task(id: url) {
            phase = .loading
            if let image = await HardenedRemoteImageLoader.loadImage(from: url) {
                phase = .loaded(image)
            } else {
                phase = .failed
            }
        }
    }
}

enum HardenedRemoteImageLoader {
    typealias HostAddressResolver = @Sendable (String) -> [String]?

    static let maxResponseBytes = 20 * 1024 * 1024
    static let maxRedirects = 5
    static let requestTimeout: TimeInterval = 10
    static let resourceTimeout: TimeInterval = 20

    static func makeEphemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 2
        return configuration
    }

    static func loadImage(
        from url: URL,
        resolver: @escaping HostAddressResolver = resolveHostAddresses,
        maxResponseBytes: Int = maxResponseBytes,
        maxRedirects: Int = maxRedirects
    ) async -> NSImage? {
        guard let data = await fetchData(
            from: url,
            resolver: resolver,
            maxResponseBytes: maxResponseBytes,
            maxRedirects: maxRedirects
        ) else {
            return nil
        }
        return decodeValidatedImage(from: data)
    }

    static func decodeValidatedImage(from data: Data) -> NSImage? {
        guard ImageOpenPolicy.evaluate(data) == .displayable else {
            return nil
        }
        guard let image = NSImage(data: data), image.isValid else {
            return nil
        }
        return image
    }

    static func validateRemoteURL(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return nil
        }
        guard isAllowedRemoteHost(rawHost) else {
            return nil
        }
        return url
    }

    static func validateAndResolve(
        _ url: URL,
        resolver: HostAddressResolver = resolveHostAddresses
    ) -> URL? {
        guard let validated = validateRemoteURL(url),
              let rawHost = validated.host,
              let host = normalizedHost(rawHost)
        else {
            return nil
        }
        if let ipPublic = classifyIPLiteral(host) {
            return ipPublic ? validated : nil
        }
        guard let addresses = resolver(host), !addresses.isEmpty else {
            return nil
        }
        guard addresses.allSatisfy(isPublicIPAddress) else {
            return nil
        }
        return validated
    }

    static func validateRedirect(
        currentRedirectCount: Int,
        newURL: URL?,
        maxRedirects: Int = maxRedirects,
        resolver: HostAddressResolver = resolveHostAddresses
    ) -> URL? {
        guard currentRedirectCount < maxRedirects,
              let newURL
        else {
            return nil
        }
        return validateAndResolve(newURL, resolver: resolver)
    }

    static func isAllowedRemoteHost(_ rawHost: String) -> Bool {
        guard let host = normalizedHost(rawHost) else {
            return false
        }
        if let ipPublic = classifyIPLiteral(host) {
            return ipPublic
        }
        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".localdomain")
            || host.hasSuffix(".home.arpa")
            || !host.contains(".")
        {
            return false
        }
        return true
    }

    static func isPublicIPAddress(_ address: String) -> Bool {
        guard let normalized = normalizedHost(address),
              let isPublic = classifyIPLiteral(normalized)
        else {
            return false
        }
        return isPublic
    }

    static func resolveHostAddresses(_ host: String) -> [String]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            return nil
        }
        defer { freeaddrinfo(first) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let addr = current.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(
                    addr,
                    current.pointee.ai_addrlen,
                    &buffer,
                    socklen_t(buffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if status == 0 {
                    addresses.append(String(cString: buffer))
                }
            }
            cursor = current.pointee.ai_next
        }
        return addresses.isEmpty ? nil : addresses
    }

    private static func normalizedHost(_ rawHost: String) -> String? {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, !host.contains("%") else {
            return nil
        }
        return host
    }

    private static func classifyIPLiteral(_ host: String) -> Bool? {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return isPublicIPv4(UInt32(bigEndian: addr4.s_addr))
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return isPublicIPv6(addr6)
        }
        if inet_aton(host, &addr4) != 0 {
            return isPublicIPv4(UInt32(bigEndian: addr4.s_addr))
        }
        return nil
    }

    private static func isPublicIPv4(_ address: UInt32) -> Bool {
        let blockedRanges: [ClosedRange<UInt32>] = [
            0x00000000...0x00FFFFFF,
            0x0A000000...0x0AFFFFFF,
            0x64400000...0x647FFFFF,
            0x7F000000...0x7FFFFFFF,
            0xA9FE0000...0xA9FEFFFF,
            0xAC100000...0xAC1FFFFF,
            0xC0000000...0xC00000FF,
            0xC0000200...0xC00002FF,
            0xC0A80000...0xC0A8FFFF,
            0xC6120000...0xC613FFFF,
            0xC6336400...0xC63364FF,
            0xCB007100...0xCB0071FF,
            0xE0000000...0xFFFFFFFF,
        ]
        return !blockedRanges.contains { $0.contains(address) }
    }

    private static func isPublicIPv6(_ address: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return false }

        if bytes.allSatisfy({ $0 == 0 }) {
            return false
        }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return false
        }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicIPv4(ipv4)
        }
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicIPv4(ipv4)
        }
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 })
        {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicIPv4(ipv4)
        }
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4] == 0x00 && bytes[5] == 0x01
        {
            return false
        }
        if (bytes[0] & 0xFE) == 0xFC {
            return false
        }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return false
        }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 {
            return false
        }
        if bytes[0] == 0xFF {
            return false
        }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 {
            return false
        }
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
            return false
        }
        return true
    }

    private static func fetchData(
        from url: URL,
        resolver: @escaping HostAddressResolver,
        maxResponseBytes: Int,
        maxRedirects: Int
    ) async -> Data? {
        guard let validatedURL = validateAndResolve(url, resolver: resolver) else {
            return nil
        }
        if Task.isCancelled {
            return nil
        }

        let delegate = RemoteImageFetchDelegate(
            resolver: resolver,
            maxResponseBytes: maxResponseBytes,
            maxRedirects: maxRedirects
        )
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(
            configuration: makeEphemeralConfiguration(),
            delegate: delegate,
            delegateQueue: queue
        )

        var request = URLRequest(url: validatedURL)
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = requestTimeout

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.start(session: session, request: request, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class RemoteImageFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let resolver: HardenedRemoteImageLoader.HostAddressResolver
    private let maxResponseBytes: Int
    private let maxRedirects: Int
    private let lock = NSLock()

    private var continuation: CheckedContinuation<Data?, Never>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var isCancelled = false
    private var redirectCount = 0
    private var rejected = false
    private var receivedData = Data()

    init(
        resolver: @escaping HardenedRemoteImageLoader.HostAddressResolver,
        maxResponseBytes: Int,
        maxRedirects: Int
    ) {
        self.resolver = resolver
        self.maxResponseBytes = maxResponseBytes
        self.maxRedirects = maxRedirects
    }

    func start(
        session: URLSession,
        request: URLRequest,
        continuation: CheckedContinuation<Data?, Never>
    ) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(returning: nil)
            return
        }
        let dataTask = session.dataTask(with: request)
        self.session = session
        self.task = dataTask
        self.continuation = continuation
        lock.unlock()
        dataTask.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTask = task
        let activeSession = session
        let activeContinuation = continuation
        continuation = nil
        task = nil
        session = nil
        lock.unlock()

        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
        activeContinuation?.resume(returning: nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = HardenedRemoteImageLoader.validateRedirect(
            currentRedirectCount: redirectCount,
            newURL: request.url,
            maxRedirects: maxRedirects,
            resolver: resolver
        ) else {
            rejected = true
            completionHandler(nil)
            task.cancel()
            return
        }
        redirectCount += 1
        var sanitized = URLRequest(url: nextURL)
        sanitized.httpShouldHandleCookies = false
        sanitized.cachePolicy = .reloadIgnoringLocalCacheData
        sanitized.timeoutInterval = HardenedRemoteImageLoader.requestTimeout
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !rejected,
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode)
        else {
            rejected = true
            completionHandler(.cancel)
            return
        }
        if httpResponse.expectedContentLength > Int64(maxResponseBytes) {
            rejected = true
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !rejected else { return }
        if receivedData.count + data.count > maxResponseBytes {
            rejected = true
            dataTask.cancel()
            return
        }
        receivedData.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Data?
        if error == nil, !rejected, !receivedData.isEmpty {
            result = receivedData
        } else {
            result = nil
        }

        lock.lock()
        let activeContinuation = continuation
        continuation = nil
        self.task = nil
        self.session = nil
        lock.unlock()

        session.finishTasksAndInvalidate()
        activeContinuation?.resume(returning: result)
    }
}
