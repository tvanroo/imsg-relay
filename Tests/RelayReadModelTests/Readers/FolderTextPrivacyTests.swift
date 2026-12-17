import Foundation
import Testing

@testable import RelayReadModel

@Suite("Folder detail text privacy")
struct FolderTextPrivacyTests {
  private let file = URL(fileURLWithPath: "/Users/Fixture Person/Vault/Project Diary.md")
  private func clean(_ text: String) throws -> String {
    try FolderTextPrivacy.clean(text, file: file, deadline: .now.advanced(by: .seconds(5)))
  }

  @Test func preservesProse() throws {
    #expect(try clean("  Café 🐝\nPage 10\n30% complete.  ") == "Café 🐝\nPage 10\n30% complete.")
    #expect(try clean("first body ![[Other/Journal]]") == "first body")
    #expect(try clean("before \(file.path) after").hasSuffix("after"))
    #expect(try clean("verification code 512342 /Vault/Journal") == "")
  }

  @Test(arguments: [
    "/Users/Fixture Person/Vault/Secret File.md", "~/private/Diary.md", "../sibling/private.pdf",
    "./private.txt", "Vault/Hidden.md", #"C:\Users\Fixture\Hidden.doc"#, #"\\host\share\hidden"#,
    "file:private.md", "FILE:///private/tmp/uppercaseFile",
    "/private/tmp/PrivateSentinelA/SIBLING.txt",
    "/Users/Fixture (private) Report.md", "FiLe:///Users/Fixture/Hidden.md",
    "obsidian://open?vault=Examples&file=Hidden",
    "Vault%2FHidden.md", "Vault%255CHidden.md", "Vault&#x2f;Hidden.md", "Vault&sol;Hidden",
    "Vault／Hidden.md", "Vault\u{200B}/Hidden.md", "Vault∕Hidden.md", "Vault⁄Hidden.md",
    "![[Hidden image.png|thumb]]", "[[Hidden|alias]]", "![[unterminated/Hidden",
    "\"Vault/Private File.md\"", "'/Users/Fixture Person/private'", "<file:///hidden>",
  ])
  func paths(_ target: String) throws {
    #expect(try clean("Page 1\n\(target)\nPage 2") == "Page 1\n\nPage 2")
  }

  @Test func mixedContent() throws {
    let sample = """
      Follow up / planning
      <a href="private.md">Report</a> complete.
      Notes [embedded](../RELATIVE/path.md) saved.
      Sample /Users/InventedSentinel/Desktop/private.txt later.
      """
    #expect(
      try clean(sample)
        == "Follow up / planning\nReport complete.\nNotes [embedded] saved.\nSample  later.")
  }

  @Test func markdownLinks() throws {
    let source = """
      See [notes](../private (draft)/index.md) later.
      ![photo](hidden.png)
      [ref]: <Vault/Private file.md>
      Next page
      """
    #expect(try clean(source) == "See [notes] later.\n![photo]\n[ref]\nNext page")
  }

  @Test func bounds() throws {
    #expect(try clean(String(repeating: "x", count: (2 << 20) + 1)).isEmpty)
    #expect(throws: ReaderError.busy) {
      try FolderTextPrivacy.clean("safe", file: file, deadline: .now.advanced(by: .seconds(-1)))
    }
    #expect(try clean("safe " + String(repeating: "[[", count: 16384)) == "safe")
  }

  @Test func cancellation() async {
    let worker = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try clean("safe")
    }
    await #expect(throws: CancellationError.self) { try await worker.value }
  }
}
