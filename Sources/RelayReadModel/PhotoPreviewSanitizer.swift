import Foundation

#if os(macOS)
  import CoreGraphics
  import ImageIO
  import UniformTypeIdentifiers
#endif

public struct SanitizedJPEGPreview: Equatable, Sendable {
  public let data: Data
  public let width: Int
  public let height: Int

  public init(data: Data, width: Int, height: Int) {
    self.data = data
    self.width = width
    self.height = height
  }
}

public enum PhotoPreviewSanitizer {
  public static let maxPixelDimension = 1024
  public static let maxByteCount = 500_000
  private static let qualitySteps: [CGFloat] = [0.85, 0.75, 0.65, 0.55, 0.45, 0.35, 0.25, 0.15]

  public static func sanitizeStillImage(data: Data) throws -> SanitizedJPEGPreview {
    #if os(macOS)
      guard !data.isEmpty else {
        throw MCPErrorPayload.itemUnavailable()
      }

      let sourceOptions: [CFString: Any] = [
        kCGImageSourceShouldCache: false
      ]
      guard
        let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
      else {
        throw MCPErrorPayload.previewBlocked()
      }

      if let typeID = CGImageSourceGetType(imageSource) as String?,
        let utType = UTType(typeID),
        utType.conforms(to: .rawImage)
      {
        throw MCPErrorPayload.previewBlocked()
      }

      // Reject animated images (e.g. animated GIF/HEICS/WebP) or multi-frame containers if > 1 frame?
      // Still photos have 1 primary image frame.
      let thumbOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
        kCGImageSourceShouldCache: false,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard
        let orientedImage = CGImageSourceCreateThumbnailAtIndex(
          imageSource, 0, thumbOptions as CFDictionary)
      else {
        throw MCPErrorPayload.previewBlocked()
      }

      let width = orientedImage.width
      let height = orientedImage.height
      guard width >= 1, height >= 1, width <= maxPixelDimension, height <= maxPixelDimension else {
        throw MCPErrorPayload.previewBlocked()
      }

      // Redraw into uncalibrated DeviceRGB CGContext to drop any embedded ICC profile and alpha channel.
      guard
        let strippedImage = redrawWithoutColorProfile(orientedImage, width: width, height: height)
      else {
        throw MCPErrorPayload.previewBlocked()
      }

      let sourceProps =
        CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] ?? [:]

      for quality in qualitySteps {
        let outData = NSMutableData()
        guard
          let destination = CGImageDestinationCreateWithData(
            outData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
          )
        else {
          throw MCPErrorPayload.previewBlocked()
        }

        var encodeProps: [CFString: Any] = [
          kCGImageDestinationLossyCompressionQuality: quality,
          kCGImagePropertyOrientation: 1,
        ]
        for key in [
          kCGImagePropertyExifDictionary,
          kCGImagePropertyGPSDictionary,
          kCGImagePropertyTIFFDictionary,
          kCGImagePropertyIPTCDictionary,
        ] {
          if let value = sourceProps[key] {
            encodeProps[key] = value
          }
        }
        CGImageDestinationAddImage(destination, strippedImage, encodeProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
          continue
        }

        let jpegData = outData as Data
        if jpegData.count >= 1, jpegData.count <= maxByteCount,
          verifyDecodedDimensions(jpegData, expectedWidth: width, expectedHeight: height)
        {
          return SanitizedJPEGPreview(data: jpegData, width: width, height: height)
        }
      }

      // Fail closed if iterative quality step-down cannot fit within 500,000 bytes.
      throw MCPErrorPayload.previewBlocked()
    #else
      throw MCPErrorPayload.previewBlocked()
    #endif
  }

  #if os(macOS)
    private static func redrawWithoutColorProfile(_ image: CGImage, width: Int, height: Int)
      -> CGImage?
    {
      let colorSpace = CGColorSpaceCreateDeviceRGB()
      let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
      guard
        let context = CGContext(
          data: nil,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        )
      else {
        return nil
      }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return context.makeImage()
    }

    private static func verifyDecodedDimensions(
      _ jpegData: Data,
      expectedWidth: Int,
      expectedHeight: Int
    ) -> Bool {
      guard let verifySource = CGImageSourceCreateWithData(jpegData as CFData, nil),
        let props = CGImageSourceCopyPropertiesAtIndex(verifySource, 0, nil) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int,
        let h = props[kCGImagePropertyPixelHeight] as? Int
      else {
        return false
      }
      return w >= 1 && h >= 1 && w <= maxPixelDimension && h <= maxPixelDimension
        && w == expectedWidth && h == expectedHeight
    }

    /// Removes all APP1-APP15 (EXIF, XMP, ICC, IPTC, Adobe) and COM markers from a JPEG
    /// while preserving SOI, APP0 (JFIF), quantization/Huffman/frame tables, and entropy scan data.
    private static func stripNonJFIFMetadataSegments(_ data: Data) -> Data {
      let bytes = [UInt8](data)
      guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
        return data
      }

      var out = Data([0xFF, 0xD8])
      var i = 2
      while i < bytes.count {
        if bytes[i] != 0xFF {
          out.append(contentsOf: bytes[i...])
          break
        }
        // Skip fill bytes
        while i + 1 < bytes.count && bytes[i + 1] == 0xFF {
          i += 1
        }
        guard i + 1 < bytes.count else { break }
        let marker = bytes[i + 1]

        // Start of Scan (SOS) or EOI: copy rest of stream verbatim.
        if marker == 0xDA || marker == 0xD9 {
          out.append(contentsOf: bytes[i...])
          break
        }
        // Standalone markers (RSTn, TEM, etc.)
        if marker == 0x00 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 {
          out.append(contentsOf: bytes[i...(i + 1)])
          i += 2
          continue
        }
        guard i + 3 < bytes.count else {
          out.append(contentsOf: bytes[i...])
          break
        }
        let segLen = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
        guard segLen >= 2, i + 2 + segLen <= bytes.count else {
          out.append(contentsOf: bytes[i...])
          break
        }

        let isStrippable = (marker >= 0xE1 && marker <= 0xEF) || marker == 0xFE
        if !isStrippable {
          out.append(contentsOf: bytes[i..<(i + 2 + segLen)])
        }
        i += 2 + segLen
      }
      return out
    }
  #endif
}
