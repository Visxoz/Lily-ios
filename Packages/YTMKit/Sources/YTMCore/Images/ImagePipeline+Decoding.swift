import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ImagePipeline {
    /// For keeping on disk, or cut to its middle square and scaled while encoding to at most square pixels a side
    public static func jpeg(_ image: CGImage, square: Int? = nil, quality: Double = 0.85) -> Data? {
        let side = min(image.width, image.height)
        let middle = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        let data = NSMutableData()
        guard let cut = square == nil ? image : image.cropping(to: middle),
              let jpeg = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        // ImageIO scales a smaller picture up to the size given
        options[kCGImageDestinationImageMaxPixelSize] = square.map { min($0, side) }
        CGImageDestinationAddImage(jpeg, cut, options as CFDictionary)
        return CGImageDestinationFinalize(jpeg) ? data as Data : nil
    }

    static func source(_ data: Data) -> (CGImageSource, Int, Int)? {
        let start = data.startIndex
        // ImageIO can call a half-downloaded JPEG complete, so look for the end marker anywhere as metadata may trail it
        if data.count >= 2, data[start] == 0xff, data[start + 1] == 0xd8,
           data.range(of: Self.jpegEOI, options: .backwards) == nil { return nil }
        // Check RIFF WebP declared payload length so truncated WebP frames aren't decoded or cached
        if data.count >= 4,
           data[start] == 0x52, data[start + 1] == 0x49, data[start + 2] == 0x46, data[start + 3] == 0x46 {
            guard data.count >= 12 else { return nil }
            if data[start + 8] == 0x57, data[start + 9] == 0x45, data[start + 10] == 0x42, data[start + 11] == 0x50 {
                let riffSize = UInt64(data[start + 4])
                    | (UInt64(data[start + 5]) << 8)
                    | (UInt64(data[start + 6]) << 16)
                    | (UInt64(data[start + 7]) << 24)
                guard UInt64(data.count) >= riffSize + 8 else { return nil }
            }
        }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height
        else { return nil }
        return (source, width, height)
    }

    /// The view crops to fill, so the shorter side needs to reach the edge drawn
    static func decode(_ data: Data, edge: Int, maxWidth: Int? = nil) -> CGImage? {
        guard let (source, width, height) = source(data) else { return nil }
        let shorter = min(width, height)
        let longer = max(width, height)
        let longest = shorter > edge ? (longer * edge + shorter - 1) / shorter : longer
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // An extreme shape is bounded too, as a song file's own picture may be any
            kCGImageSourceThumbnailMaxPixelSize: min(longest, edge * 4),
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        guard let maxWidth, image.width > maxWidth else { return image }
        return middle(of: image, width: maxWidth) ?? image
    }

    /// Downscales a larger in-memory image so its shorter side matches `edge` without touching the network
    public static func scaleDown(_ image: CGImage, edge: Int) -> CGImage? {
        let width = image.width, height = image.height
        let shorter = min(width, height)
        guard shorter > edge else { return image }
        let targetW = (width * edge + shorter / 2) / shorter
        let targetH = (height * edge + shorter / 2) / shorter
        let maxSide = edge * 4
        let (outW, outH): (Int, Int)
        if max(targetW, targetH) > maxSide {
            let longer = max(width, height)
            outW = max(1, (width * maxSide + longer / 2) / longer)
            outH = max(1, (height * maxSide + longer / 2) / longer)
        } else {
            (outW, outH) = (targetW, targetH)
        }
        guard let context = bitmapContext(like: image, width: outW, height: outH) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return context.makeImage()
    }

    /// Drawn into a bitmap of its own, as `cropping(to:)` would keep the whole decode alive behind the cut.
    private static func middle(of image: CGImage, width: Int) -> CGImage? {
        guard let context = bitmapContext(like: image, width: width, height: image.height) else { return nil }
        let left = (image.width - width) / 2
        context.draw(image, in: CGRect(x: -left, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func bitmapContext(like image: CGImage, width: Int, height: Int) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        // An opaque photograph stays opaque, so it is drawn without blending.
        let alpha: CGImageAlphaInfo = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
            ? .noneSkipFirst : .premultipliedFirst
        guard let space else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }
}
