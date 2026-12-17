import Foundation
import PhotosRelayCore
import RelayCore
import Testing

@testable import RelayReadModel

@Suite("Apple Photos display metadata")
struct PhotoDisplayMetadataTests {
  private func photo(
    title: String? = nil, caption: String? = nil, values: [String] = [],
    filename: String = "IMG_1001.JPG"
  ) -> PhotosAssetDescriptor {
    PhotosAssetDescriptor(
      localIdentifier: "STILL-UUID-001/L0/001", creationDate: Date(timeIntervalSince1970: 0),
      mediaType: "image", albumNames: values, caption: caption, title: title, keywords: values,
      faceRegions: values.map {
        FaceRegion(personName: $0, centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.5)
      },
      searchTokens: values,
      resources: [
        PhotosResourceDescriptor(
          kind: .originalPhoto, archivedFilename: "original.jpg", originalFilename: filename,
          uti: "public.jpeg")
      ])
  }

  @Test func titlePreferenceAndOrder() {
    let metadata = PhotoDisplayMetadata(
      photo(title: " Beach Sunset ", caption: "Sunset 🌅 ", values: [" Zoe ", "Ada", "Zoe", " "]))
    #expect(metadata.title == "Beach Sunset")
    #expect(metadata.caption == "Sunset 🌅")
    #expect(metadata.people == ["Ada", "Zoe"])
    #expect(metadata.albums == ["Zoe", "Ada"])
    #expect(metadata.tokens == metadata.albums)
    #expect(metadata.keywords == metadata.albums)
    #expect(PhotoDisplayMetadata(photo(title: " ", caption: "Evening")).title == "Evening")
    #expect(PhotoDisplayMetadata(photo(title: "password", caption: "Evening")).title == "Evening")
    #expect(PhotoDisplayMetadata(photo()).title == "IMG_1001.JPG")
    #expect(
      PhotoDisplayMetadata(photo(filename: "Walk in the park.HEIC")).title
        == "Walk in the park.HEIC")
  }

  @Test(arguments: [
    "verification code 512342", "api_key: fixture", "../hidden/photo.jpg",
    "C:\\Users\\Fixture\\Private.jpg", "Vault%252FPhoto.jpg", "Vault&#47;Private",
    "file:///Users/Fixture/Photo.jpg", "Vault／Hidden", "Vault%EF%BC%8FPrivate",
  ])
  func rejectEveryField(_ hidden: String) {
    let asset = photo(title: hidden, caption: hidden, values: [hidden, "Safe"], filename: hidden)
    let metadata = PhotoDisplayMetadata(asset)
    #expect(metadata.title == "Photo")
    #expect(metadata.caption == nil)
    for items in [metadata.albums, metadata.people, metadata.tokens, metadata.keywords] {
      #expect(items == ["Safe"])
    }
  }

  @Test func phraseReassembly() {
    let metadata = PhotoDisplayMetadata(photo(values: ["verification", "code"]))
    #expect(metadata.tokens.isEmpty)
  }

  @Test func aggregateBudgets() {
    for width in [1, 130, 256] {
      let oversized = String(repeating: "🌅", count: 513)
      let values = (0..<256).map { "item\($0)" + String(repeating: "x", count: width) }
      let metadata = PhotoDisplayMetadata(
        photo(title: oversized, caption: oversized, values: values))
      #expect(metadata.title == "IMG_1001.JPG")
      #expect(metadata.caption == nil)
      for list in [metadata.albums, metadata.people, metadata.tokens, metadata.keywords] {
        #expect(list.count <= 32)
        #expect(list.joined().utf8.count <= 1024)
        if width == 1 { #expect(list.count == 32) }
        if width == 256 { #expect(list.isEmpty) }
      }
    }
  }
}
