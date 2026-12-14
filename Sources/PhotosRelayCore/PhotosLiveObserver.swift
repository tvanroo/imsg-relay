import Foundation

#if os(macOS)
  import Photos

  /// Watches `PHPhotoLibrary` for live additions, edits, metadata changes, and deletions,
  /// forwarding affected local identifiers to `PhotosRelayPipeline.processLiveChanges`.
  public final class PhotosLiveObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable
  {
    private let lock = NSLock()
    private var fetchResult: PHFetchResult<PHAsset>?
    private var isRegistered = false
    private let onChangedIdentifiers: @Sendable ([String]) -> Void

    public init(onChangedIdentifiers: @escaping @Sendable ([String]) -> Void) {
      self.onChangedIdentifiers = onChangedIdentifiers
      super.init()
    }

    public func startObserving() {
      lock.lock()
      defer { lock.unlock() }
      guard !isRegistered else { return }
      let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      guard status == .authorized || status == .limited else { return }

      let options = PHFetchOptions()
      options.includeHiddenAssets = true
      fetchResult = PHAsset.fetchAssets(with: options)
      PHPhotoLibrary.shared().register(self)
      isRegistered = true
    }

    public func stopObserving() {
      lock.lock()
      defer { lock.unlock() }
      guard isRegistered else { return }
      PHPhotoLibrary.shared().unregisterChangeObserver(self)
      isRegistered = false
      fetchResult = nil
    }

    public func photoLibraryDidChange(_ changeInstance: PHChange) {
      var changedIDs: Set<String> = []
      var hasDeletions = false

      lock.lock()
      if let currentFetch = fetchResult,
        let details = changeInstance.changeDetails(for: currentFetch)
      {
        fetchResult = details.fetchResultAfterChanges
        for obj in details.insertedObjects {
          changedIDs.insert(obj.localIdentifier)
        }
        for obj in details.changedObjects {
          changedIDs.insert(obj.localIdentifier)
        }
        if !details.removedObjects.isEmpty {
          hasDeletions = true
        }
      }
      lock.unlock()

      if hasDeletions {
        // Empty array signals full inventory reconciliation for deletions
        onChangedIdentifiers([])
      } else if !changedIDs.isEmpty {
        onChangedIdentifiers(Array(changedIDs).sorted())
      }
    }
  }
#else
  public final class PhotosLiveObserver: @unchecked Sendable {
    public init(onChangedIdentifiers: @escaping @Sendable ([String]) -> Void) {}
    public func startObserving() {}
    public func stopObserving() {}
  }
#endif
