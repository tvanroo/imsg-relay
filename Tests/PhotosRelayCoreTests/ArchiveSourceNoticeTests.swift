import Foundation
import Testing

@testable import PhotosRelayCore
@testable import RelayCore

@Suite("Source notices in archive metadata")
struct ArchiveSourceNoticeTests {
  @Test("A legacy manifest decodes without inventing a notice")
  func legacyManifest() throws {
    let data = Data(
      """
      {"assetID":"fixed","revisionName":"r1","revisionNumber":1,"revisionFingerprint":"fp",
       "createdAt":0,"effectiveCreationDate":0,"mediaType":"note"}
      """.utf8)
    let manifest = try JSONDecoder().decode(ArchiveManifest.self, from: data)
    #expect(manifest.sourceNotice == nil)
    #expect(manifest.revisionFingerprint == "fp")
    let encoded = try JSONEncoder().encode(manifest)
    #expect(!String(decoding: encoded, as: UTF8.self).contains("sourceNotice"))
  }

  @Test("Only the photo sidecar receives escaped text, without changing content or identity")
  func photoArchive() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try SourceNotice.$settingsFile.withValue(root.appendingPathComponent("settings.json")) {
      var settings = SourceNotice.Settings()
      settings.overrides["photos"] = #"Do & don't <read> "{source}""#
      try settings.save()
      let asset = PhotosAssetDescriptor(
        localIdentifier: "test", creationDate: Date(timeIntervalSince1970: 1_700_000_000),
        mediaType: "image", latitude: 1.5, longitude: -2.5, caption: "Original caption",
        title: "Original title", resources: [])
      let media = Data("JPEG fixture".utf8)
      let mediaURL = root.appendingPathComponent("original.jpg")
      try media.write(to: mediaURL)
      let components = [
        ManifestComponent(
          role: "original_photo", filename: "original.jpg", byteSize: Int64(media.count),
          sha256: DigestUtils.sha256Hex(data: media))
      ]
      let fingerprint = try SidecarWriter.computeRevisionFingerprint(
        asset: asset, componentDigests: components)
      let manifest = try SidecarWriter.writeSidecarAndManifest(
        for: asset, stagedDirectory: root, exportedMediaComponents: components,
        revisionNumber: 1, fingerprint: fingerprint)
      #expect(manifest.sourceNotice == nil)
      #expect(manifest.components.first == components.first)
      #expect(try Data(contentsOf: mediaURL) == media)
      let xmp = try Data(contentsOf: root.appendingPathComponent("metadata.xmp"))
      #expect(manifest.components.last?.sha256 == DigestUtils.sha256Hex(data: xmp))
      let parsed = try XMPReader.parse(data: xmp)
      #expect(parsed.description == asset.caption)
      #expect(parsed.title == asset.title)
      #expect(parsed.gpsLatitude == asset.latitude)
      #expect(parsed.gpsLongitude == asset.longitude)
      let minimal = try #require(PhotoSourceXMP.noticeOnly)
      let companion = try XMPReader.parse(data: minimal)
      #expect(companion.description == nil)
      #expect(companion.gpsLatitude == nil)
      for bytes in [xmp, minimal] {
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.components(separatedBy: "macrelay:SourceNotice=").count == 2)
        #expect(text.contains("Do &amp; don&apos;t &lt;read&gt; &quot;Photos&quot;"))
      }
      settings.disabled = ["photos"]
      try settings.save()
      #expect(!SidecarWriter.renderXMP(for: asset).contains("macrelay:SourceNotice="))
      #expect(PhotoSourceXMP.noticeOnly == nil)
      let unchanged = try SidecarWriter.computeRevisionFingerprint(
        asset: asset, componentDigests: manifest.components)
      #expect(unchanged == fingerprint)
    }
  }
}
