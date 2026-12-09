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

    struct InspectedImage {
        let source: CGImageSource
        let typeIdentifier: String
        let pixelSize: CGSize
    }

    enum Inspection {
        case displayable(InspectedImage)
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

    static func evaluate(_ url: URL) -> Decision {
        switch inspect(url) {
        case .displayable:
            return .displayable
        case .exceedsPixelLimit:
            return .exceedsPixelLimit
        case .notImage:
            return .notImage
        }
    }

    static func inspect(_ url: URL) -> Inspection {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let type = CGImageSourceGetType(source)
        else {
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

        var firstFrameSize: CGSize?
        var totalPixels: Int64 = 0
        for index in 0..<frameCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
                  width > 0,
                  height > 0
            else {
                return .notImage
            }

            if index == 0 {
                firstFrameSize = CGSize(width: Double(width), height: Double(height))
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

        guard let pixelSize = firstFrameSize else {
            return .notImage
        }

        return .displayable(
            InspectedImage(
                source: source,
                typeIdentifier: typeIdentifier,
                pixelSize: pixelSize
            )
        )
    }
}
