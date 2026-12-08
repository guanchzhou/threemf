import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Guards against PNG pixel bombs: small compressed files that expand to huge bitmaps.
public enum SafePNGValidator {
    public static let maxPixelDimension = 8192
    public static let maxPixelCount = 16_777_216 // 16 MP

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public enum ValidationError: Error, Equatable {
        case invalidImage
        case dimensionsTooLarge
    }

    public static func validatePNGData(_ data: Data) throws {
        _ = try validatedSource(data)
    }

    /// Returns an image source only for a single-image PNG within the pixel caps. ImageIO
    /// sniffs content, so without the signature and type checks a TIFF, JPEG, or multi-frame
    /// file named `.png` would reach its decoder.
    private static func validatedSource(_ data: Data) throws -> CGImageSource {
        guard data.starts(with: pngSignature) else {
            throw ValidationError.invalidImage
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(
                  source,
                  0,
                  options
              ) as? [CFString: Any]
        else {
            throw ValidationError.invalidImage
        }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard isAllowedPixelSize(width: width, height: height) else {
            throw ValidationError.dimensionsTooLarge
        }
        return source
    }

    /// Overflow-safe dimension check. `width * height` on a crafted IHDR can trap.
    public static func isAllowedPixelSize(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= maxPixelDimension, height <= maxPixelDimension
        else { return false }
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixelCount <= maxPixelCount
    }

    /// Validates the PNG, then decodes it eagerly with its longest edge at most `maxPixelSize`
    /// so the full-resolution bitmap is never allocated. Smaller images are not upscaled.
    public static func cgImage(fromPNG data: Data, maxPixelSize: Int) -> CGImage? {
        guard let image = try? decodeValidatedCGImage(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return image
    }

    /// Single ImageIO pass: dimension validation plus scaled decode.
    static func validatedPNGAndCGImage(
        from data: Data,
        maxPixelSize: Int
    ) throws -> (pngData: Data, image: CGImage) {
        let image = try decodeValidatedCGImage(from: data, maxPixelSize: maxPixelSize)
        return (data, image)
    }

    static func decodeValidatedCGImage(from data: Data, maxPixelSize: Int) throws -> CGImage {
        guard maxPixelSize > 0 else {
            throw ValidationError.invalidImage
        }
        let source = try validatedSource(data)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw ValidationError.invalidImage
        }
        return image
    }
}
