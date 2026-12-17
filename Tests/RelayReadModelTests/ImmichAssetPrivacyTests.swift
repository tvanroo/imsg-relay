import Foundation
import Testing

@testable import RelayReadModel

@Suite("Immich asset eligibility")
struct ImmichAssetPrivacyTests {
  private let id = "5df678c1-82fd-44e2-b098-c554307e709a"

  private var current: [String: Any] {
    [
      "id": id, "type": "IMAGE", "visibility": "timeline", "isArchived": false,
      "isTrashed": false, "isOffline": false, "hasMetadata": true,
    ]
  }

  @Test func currentAndLegacy() throws {
    let data = try JSONSerialization.data(withJSONObject: current)
    let parsed = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(ImmichAssetPrivacy.eligible(parsed))
    var asset = current
    asset["type"] = "VIDEO"
    asset["isArchived"] = nil
    #expect(ImmichAssetPrivacy.eligible(asset))
    asset["visibility"] = nil
    #expect(!ImmichAssetPrivacy.eligible(asset))
    asset["isArchived"] = false
    #expect(ImmichAssetPrivacy.eligible(asset))
    asset["isArchived"] = 0
    #expect(!ImmichAssetPrivacy.eligible(asset))
    asset["isArchived"] = false
    asset["isTrashed"] = nil
    #expect(!ImmichAssetPrivacy.eligible(asset))
  }

  @Test func missingAndInconsistentState() {
    for key in ["id", "type", "isTrashed"] {
      var asset = current
      asset[key] = nil
      #expect(!ImmichAssetPrivacy.eligible(asset))
    }
    let denied: [String: [Any]] = [
      "id": ["../asset", NSNull(), 0],
      "type": ["AUDIO", "OTHER", "image", NSNull()],
      "visibility": ["archive", "hidden", "locked", "TIMELINE", "new", false, NSNull()],
      "status": ["trashed", "deleted", "unknown", NSNull()],
      "trashedAt": ["2026-06-15", false, ""],
      "deletedAt": ["2026-06-15", false, ""],
      "isVisible": [false, 1, "true", NSNull()],
      "hasMetadata": [false, 1, NSNull()],
    ]
    for (key, values) in denied {
      for value in values {
        var asset = current
        asset[key] = value
        #expect(!ImmichAssetPrivacy.eligible(asset))
      }
    }
  }

  @Test(arguments: ["isArchived", "isTrashed", "isHidden", "isLocked", "isOffline", "isDeleted"])
  func badFlags(_ key: String) throws {
    let denied: [Any] = [true, "false", 0, 1, NSNull(), []]
    for value in denied {
      var asset = current
      asset[key] = value
      let data = try JSONSerialization.data(withJSONObject: asset)
      let parsed = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      #expect(!ImmichAssetPrivacy.eligible(parsed))
    }
  }

  @Test func idsAreSingleCanonicalComponents() {
    #expect(ImmichAssetPrivacy.validID(id))
    #expect(ImmichAssetPrivacy.validID(id.uppercased()))
    for invalid in [
      "", id + "\u{0}", "../" + id, id + "?raw", "{\(id)}",
      id.replacingOccurrences(of: "-", with: ""),
    ] {
      #expect(!ImmichAssetPrivacy.validID(invalid))
    }
  }

  @Test func hiddenOrMalformedPeopleAreNotNamed() throws {
    let person: [String: Any] = ["name": "Avery", "isHidden": false]
    #expect(ImmichAssetPrivacy.personName(person) == "Avery")
    for flag in [true, NSNull(), "false", 0, 1] as [Any] {
      var malformed = person
      malformed["isHidden"] = flag
      let data = try JSONSerialization.data(withJSONObject: malformed)
      let value = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      #expect(ImmichAssetPrivacy.personName(value) == nil)
    }
  }

  @Test func displayText() {
    #expect(ImmichAssetPrivacy.text("  Café 🌻  ") == "Café 🌻")
    #expect(ImmichAssetPrivacy.text("Family / Friends") == "Family / Friends")
    #expect(ImmichAssetPrivacy.text("IMG_1234.HEIC") == "IMG_1234.HEIC")
    #expect(ImmichAssetPrivacy.text("50% complete") == "50% complete")
    #expect(ImmichAssetPrivacy.text(nil) == nil)
    #expect(ImmichAssetPrivacy.text(String(repeating: "🐝", count: 1025)) == nil)
  }

  @Test(arguments: [
    " ", "verification code 512342", "api_key: fixture", "Field /Users/Fixture/Photo.jpg",
    "album/photo.jpg", "File:///private/file.jpg", "file:private.jpg", #"..\private\file.jpg"#,
    "Vault%252FPrivate", "Vault&#47;Private", "Vault／Private", "Vault%EF%BC%8FPrivate",
  ])
  func suppressUnsafeMetadata(_ value: String) {
    #expect(ImmichAssetPrivacy.text(value) == nil)
  }
}
