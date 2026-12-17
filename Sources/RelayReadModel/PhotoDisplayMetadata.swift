import PhotosRelayCore

/// The single set of display and search strings for an Apple Photos record.
/// Bound each list independently so a large album list cannot crowd out people or tags.
struct PhotoDisplayMetadata {
  let title: String
  let caption: String?
  let albums: [String]
  let people: [String]
  let tokens: [String]
  let keywords: [String]

  init(_ asset: PhotosAssetDescriptor) {
    let safeCaption = Self.field(asset.caption, maxBytes: 2048)
    caption = safeCaption
    title =
      Self.field(asset.title, maxBytes: 512)
      ?? safeCaption.flatMap { $0.utf8.count <= 512 ? $0 : nil }
      ?? Self.field(
        PhotosProjectionHelper.primaryStillResource(for: asset)?.originalFilename, maxBytes: 512)
      ?? Self.field(asset.resources.first?.originalFilename, maxBytes: 512)
      ?? "Photo"
    albums = Self.list(asset.albumNames)
    people = Self.list(asset.faceRegions.lazy.map(\.personName)).sorted()
    tokens = Self.list(asset.searchTokens)
    keywords = Self.list(asset.keywords)
  }

  private static func field(_ value: String?, maxBytes: Int) -> String? {
    // Share ReaderPrivacy.clean and the encoded-path checks with Immich.
    // Never truncate before validation or extract the leaf of a rejected path.
    guard let value, value.utf8.count <= maxBytes,
      let safe = ImmichAssetPrivacy.text(value), safe.utf8.count <= maxBytes
    else { return nil }
    return safe
  }

  private static func list(_ values: some Sequence<String>) -> [String] {
    var output: [String] = []
    var seen = Set<String>()
    var remaining = 1024
    for value in values.prefix(64) {
      guard let safe = field(value, maxBytes: 256),
        safe.utf8.count <= remaining, seen.insert(safe).inserted
      else { continue }
      output.append(safe)
      remaining -= safe.utf8.count
      if remaining == 0 || output.count == 32 { break }
    }
    // Search can join individual terms into phrases. Reject a list that
    // reconstructs sensitive text across otherwise innocuous elements.
    guard !output.isEmpty, ImmichAssetPrivacy.text(output.joined(separator: " ")) != nil
    else { return [] }
    return output
  }
}
