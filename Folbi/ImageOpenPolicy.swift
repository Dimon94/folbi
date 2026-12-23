import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 图片打开策略判定器。它拥有内容白名单和像素上限，不负责解码或展示。
/// 测试坐标：repo://FolbiTests/ImageOpenPolicyTests.swift。
enum ImageOpenPolicy {
    enum Decision: Equatable {
        case displayable
        case exceedsPixelLimit
        case notImage
    }

    enum Inspection {
        case displayable(source: CGImageSource, typeIdentifier: String, firstFramePixelSize: CGSize)
        case exceedsPixelLimit
        case notImage
    }

    private static let allowedTypes = Set([
        UTType.png.identifier,
        UTType.jpeg.identifier,
        UTType.gif.identifier,
        UTType.heic.identifier,
        UTType.webP.identifier,
    ])

    private static let maxPixelCount: Int64 = 100_000_000
    private static let maxFrameCount = 500

    static func inspect(_ url: URL) -> Inspection {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
            return .notImage
        }
        return inspect(source)
    }

    static func inspect(_ data: Data) -> Inspection {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
            return .notImage
        }
        return inspect(source)
    }

    private static func inspect(_ source: CGImageSource) -> Inspection {
        guard let type = CGImageSourceGetType(source) else {
            return .notImage
        }
        let typeIdentifier = type as String
        guard allowedTypes.contains(typeIdentifier) else {
            return .notImage
        }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            return .notImage
        }
        guard frameCount <= maxFrameCount else {
            return .exceedsPixelLimit
        }

        let containerGIFProperties: [CFString: Any]? = typeIdentifier == UTType.gif.identifier
            ? (CGImageSourceCopyProperties(source, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            : nil
        let gifCanvasWidth = (containerGIFProperties?[kCGImagePropertyGIFCanvasPixelWidth] as? NSNumber)?.int64Value
        let gifCanvasHeight = (containerGIFProperties?[kCGImagePropertyGIFCanvasPixelHeight] as? NSNumber)?.int64Value

        var totalPixels: Int64 = 0
        var firstFramePixelSize: CGSize?
        for index in 0..<frameCount {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value ?? gifCanvasWidth
            let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value ?? gifCanvasHeight
            guard let width, let height, width > 0, height > 0 else {
                return .notImage
            }

            if index == 0 {
                firstFramePixelSize = CGSize(width: Double(width), height: Double(height))
            }

            let (framePixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
            if pixelOverflow {
                return .exceedsPixelLimit
            }

            let (nextTotal, totalOverflow) = totalPixels.addingReportingOverflow(framePixels)
            if totalOverflow || nextTotal > maxPixelCount {
                return .exceedsPixelLimit
            }
            totalPixels = nextTotal
        }

        guard let firstFramePixelSize else {
            return .notImage
        }

        return .displayable(
            source: source,
            typeIdentifier: typeIdentifier,
            firstFramePixelSize: firstFramePixelSize
        )
    }

    static func evaluate(_ url: URL) -> Decision {
        decision(from: inspect(url))
    }

    static func evaluate(_ data: Data) -> Decision {
        decision(from: inspect(data))
    }

    private static func decision(from inspection: Inspection) -> Decision {
        switch inspection {
        case .displayable:
            return .displayable
        case .exceedsPixelLimit:
            return .exceedsPixelLimit
        case .notImage:
            return .notImage
        }
    }
}
