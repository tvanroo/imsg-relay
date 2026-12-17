import Foundation
import Testing

@testable import RelayReadModel

@Suite("Mail body privacy")
struct MailMIMEPrivacyTests {
  private func body(
    _ part: String, from: String = "Pat <pat@example.invalid>",
    deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(2))
  ) throws -> String? {
    let source = "From: \(from)\r\nMessage-ID: <one@example.invalid>\r\n" + part
    let data = Data("\(source.utf8.count)\n\(source)<plist>outside</plist>".utf8)
    return try MailMIME.extract(
      data, messageID: "<one@example.invalid>", sender: "pat@example.invalid", deadline: deadline)
  }

  @Test func verifyOneSender() throws {
    let part = "Content-Type: text/plain\n\nArticle"
    #expect(try body(part, from: "pat@example.invalid") == "Article")
    #expect(try body(part, from: "\"Smith, Pat\" <pat@example.invalid>") == "Article")
    for from in [
      "other@example.invalid, Pat <pat@example.invalid>",
      "other@example.invalid <pat@example.invalid>",
      "Pat > <pat@example.invalid>", "Pat <pat@example.invalid>\r\nFrom : other@example.invalid",
    ] {
      #expect((try? body(part, from: from)) == nil)
    }
  }

  @Test func ambiguousOrProtectedHeaders() throws {
    for header in [
      "Content-Disposition : attachment", "Content-Type : application/pkcs7-mime",
      "Content-Type: text/plain\nContent-Type: application/pkcs7-mime",
      "Content-Type: text/plain\nContent-Disposition:\u{0}inline",
      "Content-Type: text/plain; charset=utf-16",
      "Content-Type: text/plain\nX-Apple-Content-Length: 450",
    ] {
      #expect((try? body(header + "\n\nUnavailable")) == nil)
    }
    #expect(throws: MailMIME.Failure.protectedMessage) {
      try body("Content-Type: multipart/signed; boundary=proof\n\nApproved")
    }
  }

  @Test func bodyAndResources() throws {
    for type in ["related", "mixed"] {
      let part = """
        Content-Type: multipart/\(type); boundary="b"

        --b
        Content-Type: text/html

        <p>Visible</p>
        --b
        Content-Type: text/plain
        Content-ID: <side@example.invalid>

        Sidecar text
        --b--
        """
      #expect(try body(part) == "Visible")
      let padded = part.replacingOccurrences(of: "--b\n", with: "--b \t\n")
      #expect(try body(padded) == "Visible")
    }
  }

  @Test func neverChooseUnrelatedResource() throws {
    let part = """
      Content-Type: multipart/related; boundary=b; start="<main@example.invalid>"

      --b
      Content-Type: text/plain
      Content-ID: <side@example.invalid>

      Sidecar text
      --b
      Content-Type: text/html
      Content-ID: <main@example.invalid>

      <p>Main text</p>
      --b--
      """
    let value = try? body(part)
    #expect(value == nil || value == "Main text")
  }

  @Test func offlineHTMLPreservesVisibleText() throws {
    let html =
      "<script>hidden</script><img src='https://example.invalid'><p>useful</p><style>.hidden</style>"
    let part =
      "Content-Type: text/html\nContent-Transfer-Encoding: base64\n\n"
      + Data(html.utf8).base64EncodedString()
    #expect(try body(part) == "useful")
    #expect(try body("Content-Type: text/html\n\n<p>It&#39;s &#x41;</p>") == "It's A")
    #expect(
      (try? body(
        "Content-Type: text/html\n\n<style>.quiet {display:none}</style><p class='quiet'>Invisible</p>"
      )) == nil)
  }

  @Test func concealedHTML() throws {
    for attribute in [
      "hidden", "aria-hidden='true'", "STYLE='display: none !important'",
      "style=\"visibility: hidden\"", "style='opacity: 0'",
      "aria-hidden = 'true'", "style = 'display:/**/none'", "style='d&#105;splay:none'",
      "style='display:n\\6f ne'", "style='content-visibility: hidden'",
    ] {
      let html = "<div \(attribute)>Outer<div>Nested</div>Tail</div><p>Visible</p>"
      #expect(try body("Content-Type: text/html\n\n" + html) == "Visible")
    }
    #expect(
      (try? body("Content-Type: text/html\n\n<p>code is &#51;&#52;&#51;&#52;&#51;&#52;</p>")) == nil
    )
    #expect((try? body("Content-Type: text/html\n\n<p>34<span>34</span>34</p>")) == nil)
  }

  @Test func plainTextAlternativesAndLimits() throws {
    let part = """
      Content-Type: multipart/alternative; boundary="m"

      --m
      Content-Type: text/html

      <p>Alternate</p>
      --m
      Content-Type: text/plain; charset="utf-8"
      Content-Transfer-Encoding: quoted-printable

      Plain=20text
      --m--
      """
    #expect(try body(part) == "Plain text")
    #expect(throws: ReaderError.busy) { try body(part, deadline: .now) }
    #expect(
      (try? body("Content-Type: text/plain\nContent-Transfer-Encoding: quoted-printable\n\nWord=+D"))
        == nil)
  }
}
