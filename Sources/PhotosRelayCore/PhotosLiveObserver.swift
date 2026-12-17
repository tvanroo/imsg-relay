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
      let identifiers = lock.withLock { () -> [String]? in
        guard let currentFetch = fetchResult,
          let details = changeInstance.changeDetails(for: currentFetch)
        else { return nil }
        fetchResult = details.fetchResultAfterChanges
        return Self.changedIdentifiers(
          incremental: details.hasIncrementalChanges,
          removed: !details.removedObjects.isEmpty,
          inserted: details.insertedObjects.map(\.localIdentifier),
          updated: details.changedObjects.map(\.localIdentifier))
      }
      if let identifiers { onChangedIdentifiers(identifiers) }
    }

    /// PhotoKit only supplies meaningful object lists for incremental changes.
    /// An empty list asks the pipeline to reconcile everything. Nil skips a no-op.
    static func changedIdentifiers(
      incremental: Bool, removed: @autoclosure () -> Bool,
      inserted: @autoclosure () -> [String], updated: @autoclosure () -> [String]
    ) -> [String]? {
      guard incremental, !removed() else { return [] }
      let identifiers = Set(inserted()).union(updated())
      return identifiers.isEmpty ? nil : identifiers.sorted()
    }
  }
#else
  public final class PhotosLiveObserver: @unchecked Sendable {
    public init(onChangedIdentifiers: @escaping @Sendable ([String]) -> Void) {}
    public func startObserving() {}
    public func stopObserving() {}
  }
#endif
