import Foundation
import RelayCore

#if os(macOS)
  import AppKit
  import CoreLocation
  import ImageIO
  import Photos
  import UniformTypeIdentifiers
#endif

extension PhotosLibraryProviding {
  func requireVisibleAccess() async throws {
    try Task.checkCancellation()
    guard await authorizationStatus().canReadAssets else {
      throw PhotosExtractionError.permissionDenied
    }
    try Task.checkCancellation()
  }
}

#if os(macOS)
  extension LivePhotosLibraryProvider {
    public func loadLocalCachedPreviewData(
      forAssetID assetID: String,
      maxPixelDimension: Int
    ) async throws -> Data? {
      try await requireVisibleAccess()
      guard let asset = Self.visibleImage(assetID) else { return nil }
      let size = max(64, min(maxPixelDimension, 2048))
      let image = await Self.requestLocalCachedCGImage(
        for: asset, targetSize: CGSize(width: size, height: size))
      try await requireVisibleAccess()
      guard let image, let current = Self.visibleImage(assetID),
        current.creationDate == asset.creationDate,
        current.modificationDate == asset.modificationDate
      else { return nil }
      try Task.checkCancellation()
      let data = Self.encodeJPEGWithAssetMetadata(cgImage: image, asset: current)
      try Task.checkCancellation()
      return data
    }

    private static func visibleImage(_ id: String) -> PHAsset? {
      guard !id.isEmpty, id.utf8.count <= 1024 else { return nil }
      let options = PHFetchOptions()
      options.includeHiddenAssets = false
      options.fetchLimit = 1
      guard
        let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
        asset.localIdentifier.utf8.elementsEqual(id.utf8), !asset.isHidden,
        asset.mediaType == .image
      else { return nil }
      return asset
    }

    static func acceptsCachedPreview(_ info: [AnyHashable: Any]?) -> Bool {
      info?[PHImageErrorKey] == nil && (info?[PHImageCancelledKey] as? Bool) != true
        && (info?[PHImageResultIsInCloudKey] as? Bool) != true
        && (info?[PHImageResultIsDegradedKey] as? Bool) != true
    }

    private static func requestLocalCachedCGImage(
      for asset: PHAsset, targetSize: CGSize
    ) async -> CGImage? {
      let options = PHImageRequestOptions()
      options.isNetworkAccessAllowed = false
      options.version = .current
      options.deliveryMode = .highQualityFormat
      options.resizeMode = .fast
      options.isSynchronous = false

      // A cancelled PhotoKit request may never invoke the callback.
      let previews = AsyncStream<CGImage> { continuation in
        let id = PHImageManager.default().requestImage(
          for: asset, targetSize: targetSize, contentMode: .aspectFit, options: options
        ) { image, info in
          defer { continuation.finish() }
          guard acceptsCachedPreview(info),
            let image = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
          else { return }
          continuation.yield(image)
        }
        continuation.onTermination = { state in
          if case .cancelled = state { PHImageManager.default().cancelImageRequest(id) }
        }
      }
      for await image in previews { return image }
      return nil
    }

    private static func encodeJPEGWithAssetMetadata(cgImage: CGImage, asset: PHAsset) -> Data? {
      let outData = NSMutableData()
      guard
        let destination = CGImageDestinationCreateWithData(
          outData,
          UTType.jpeg.identifier as CFString,
          1,
          nil
        )
      else {
        return nil
      }
      var props: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.85
      ]
      if let creationDate = asset.creationDate {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let exifDate = formatter.string(from: creationDate)
        props[kCGImagePropertyExifDictionary] = [
          kCGImagePropertyExifDateTimeOriginal: exifDate,
          kCGImagePropertyExifDateTimeDigitized: exifDate,
        ]
      }
      if let location = asset.location {
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        var gps: [CFString: Any] = [
          kCGImagePropertyGPSLatitude: abs(lat),
          kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
          kCGImagePropertyGPSLongitude: abs(lon),
          kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
        ]
        if location.verticalAccuracy >= 0 {
          gps[kCGImagePropertyGPSAltitude] = abs(location.altitude)
          gps[kCGImagePropertyGPSAltitudeRef] = location.altitude >= 0 ? 0 : 1
        }
        props[kCGImagePropertyGPSDictionary] = gps
      }
      CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        return nil
      }
      return outData as Data
    }
  }
#endif
