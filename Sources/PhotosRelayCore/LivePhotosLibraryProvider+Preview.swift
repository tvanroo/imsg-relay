import Foundation
import RelayCore

#if os(macOS)
  import AppKit
  import CoreLocation
  import ImageIO
  import Photos
  import UniformTypeIdentifiers
#endif

#if os(macOS)
  extension LivePhotosLibraryProvider {
    public func loadLocalCachedPreviewData(
      forAssetID assetID: String,
      maxPixelDimension: Int
    ) async throws -> Data? {
      let auth = await authorizationStatus()
      guard auth.canReadAssets else {
        throw PhotosExtractionError.permissionDenied
      }
      let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
      guard let phAsset = fetchResult.firstObject else {
        return nil
      }
      let clampedDim = max(64, min(maxPixelDimension, 2048))
      let targetSize = CGSize(width: clampedDim, height: clampedDim)

      // Try locally cached high-quality preview first, then fall back to fast local thumbnail.
      // Strictly isNetworkAccessAllowed = false so we NEVER trigger iCloud downloads.
      for deliveryMode in [PHImageRequestOptionsDeliveryMode.highQualityFormat, .fastFormat] {
        if let cgImage = await Self.requestLocalCachedCGImage(
          for: phAsset,
          targetSize: targetSize,
          deliveryMode: deliveryMode
        ) {
          if let data = Self.encodeJPEGWithAssetMetadata(cgImage: cgImage, asset: phAsset) {
            return data
          }
        }
      }
      return nil
    }

    private static func requestLocalCachedCGImage(
      for asset: PHAsset,
      targetSize: CGSize,
      deliveryMode: PHImageRequestOptionsDeliveryMode
    ) async -> CGImage? {
      let options = PHImageRequestOptions()
      options.isNetworkAccessAllowed = false
      options.deliveryMode = deliveryMode
      options.resizeMode = .fast
      options.isSynchronous = false

      return await withCheckedContinuation { continuation in
        let lock = NSLock()
        var resumed = false
        PHImageManager.default().requestImage(
          for: asset,
          targetSize: targetSize,
          contentMode: .aspectFit,
          options: options
        ) { image, _ in
          lock.lock()
          defer { lock.unlock() }
          guard !resumed else { return }
          resumed = true
          let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
          continuation.resume(returning: cgImage)
        }
      }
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
