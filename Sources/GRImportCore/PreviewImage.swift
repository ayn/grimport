import CoreGraphics
import CoreImage
import Foundation
import ImageIO

public enum PreviewImage {
    private static let context = CIContext()

    static func hasEmbeddedOrientation(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return embeddedOrientation(source) != nil
    }

    private static func embeddedOrientation(_ source: CGImageSource) -> Int? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let value = properties[kCGImagePropertyOrientation] as? Int,
              (1...8).contains(value) else { return nil }
        return value
    }

    /// Decode only the small camera thumbnail. Prefer its own EXIF orientation;
    /// some camera thumbnails omit that tag, so use the original's metadata in that case.
    public static func decode(_ data: Data, fallbackOrientation: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let embedded = embeddedOrientation(source)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: embedded != nil,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        guard embedded == nil, let orientation = fallbackOrientation, (2...8).contains(orientation) else { return image }
        let oriented = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
        return context.createCGImage(oriented, from: oriented.extent)
    }
}
