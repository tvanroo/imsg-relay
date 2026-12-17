import Foundation
import Testing

@testable import RelayReadModel

@Suite("Safari URL and title privacy")
struct SafariDestinationTests {
  @Test("Local hosts and credentials in host labels are never searchable")
  func blockedHosts() {
    for host in [
      "127.0.0.1", "127.1", "10.1.2.3", "0x7f.0x1", "[::1]", "printer.local",
      "preview.LOCALHOST", "backup.lan", "nas.home.arpa", "wiki.internal",
      "river-token.example.org", "apikey.example.org",
    ] {
      #expect(SafariDestination("https://\(host)/guide") == nil)
    }
  }

  @Test("Credential routes drop the path and suppress a reflected title")
  func secretPaths() throws {
    for segment in [
      "passcode", "bearer", "totp", "magiclink", "accessToken", "idtoken", "resetpassword",
    ] {
      let page = try #require(
        SafariDestination(
          "https://example.org/\(segment.lowercased())/violet", title: "Welcome Violet"))
      #expect(page.sanitized == "https://example.org")
      #expect(page.title == "example.org")
    }
  }

  @Test("Search and detail exclude stripped words even when the page echoes them")
  func reflectedSecrets() throws {
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    let store = try #require(SafariStore(directory: root, kind: .bookmarks, title: "Bookmarks"))
    for raw in [
      "https://violet:rose@example.org/guide", "https://example.org/guide?token=%2576iolet",
      "https://example.org/guide#violet", "https://example.org/violet?key=violet",
    ] {
      let item = SafariItem(
        row: 1, date: nil, identity: "fixture", title: "Welcome Violet", url: raw)
      for full in [true, false] {
        let record = try #require(item.record(store, full: full))
        #expect(record.title == "example.org")
        #expect(!record.matchesLiteralQuery("violet"))
        guard case .safari(_, _, let url, _) = record.payload else {
          Issue.record("Missing Safari record")
          return
        }
        #expect(url?.contains("violet") != true)
        if !full { #expect(url == nil) }
      }
    }
  }

  @Test("A public address cannot make a credential-bearing title searchable")
  func sensitiveTitle() throws {
    for title in ["Access token Violet", "SessionID Violet", "Passcode Violet"] {
      let page = try #require(SafariDestination("https://example.org/guide", title: title))
      #expect(page.title == "example.org")
      #expect(page.sanitized == "https://example.org/guide")
    }
  }

  @Test("Ordinary article paths and titles survive unrelated URL metadata")
  func publicArticle() throws {
    let page = try #require(
      SafariDestination(
        "https://news.example.org/travel/coastal-guide?ref=mail#top", title: "A coastal guide"))
    #expect(page.sanitized == "https://news.example.org/travel/coastal-guide")
    #expect(page.title == "A coastal guide")
  }
}
