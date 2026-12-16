import Foundation

extension IMAPGmailClient {
  // MARK: - Pure Helpers (Deterministic & Unit-Testable)

  /// Strips spaces/newlines from Google's 16-character App Password display format (`abcd efgh ijkl mnop`).
  public static func normalizeAppPassword(_ raw: String) -> String {
    String(
      raw.unicodeScalars.filter {
        !$0.properties.isWhitespace && $0.value != 0x200B && $0.value != 0xFEFF
      })
  }

  /// Quotes a string for RFC 3501 IMAP commands.
  public static func quoteIMAPString(_ value: String) -> String {
    let escaped =
      value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"\(escaped)\""
  }

  /// Parses `[APPENDUID <uidvalidity> <uid>]` from an IMAP `APPEND` OK response.
  public static func parseAppendUID(from responseText: String) -> String? {
    guard
      let regex = try? NSRegularExpression(
        pattern: #"\[APPENDUID\s+\d+\s+(\d+)\]"#,
        options: [.caseInsensitive]
      )
    else { return nil }
    let range = NSRange(responseText.startIndex..<responseText.endIndex, in: responseText)
    guard let match = regex.firstMatch(in: responseText, options: [], range: range),
      match.numberOfRanges >= 2,
      let uidRange = Range(match.range(at: 1), in: responseText)
    else { return nil }
    return String(responseText[uidRange])
  }

  /// Extracts the RFC-2822 `Date:` header from raw MIME and formats it as an IMAP `INTERNALDATE`
  /// (`"16-Dec-2026 11:30:00 -0800"`).
  public static func formatIMAPInternalDate(from rawMime: Data) -> String? {
    // Only inspect header bytes (up to first blank line or 8 KiB).
    let headerSlice = rawMime.prefix(8192)
    guard
      let text = String(data: headerSlice, encoding: .utf8)
        ?? String(data: headerSlice, encoding: .isoLatin1)
    else { return nil }

    let lines = text.components(separatedBy: "\n")
    var dateValue: String?
    for rawLine in lines {
      let line = rawLine.trimmingCharacters(in: .newlines)
      if line.isEmpty { break }
      if line.lowercased().hasPrefix("date:") {
        dateValue = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }
    guard let dateValue, !dateValue.isEmpty else { return nil }

    let parsedDate = parseRFC2822Date(dateValue)
    guard let parsedDate else { return nil }

    let out = DateFormatter()
    out.locale = Locale(identifier: "en_US_POSIX")
    out.timeZone = TimeZone(secondsFromGMT: 0)
    out.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
    return out.string(from: parsedDate)
  }

  private static func parseRFC2822Date(_ value: String) -> Date? {
    let formats = [
      "EEE, dd MMM yyyy HH:mm:ss Z",
      "EEE, d MMM yyyy HH:mm:ss Z",
      "dd MMM yyyy HH:mm:ss Z",
      "d MMM yyyy HH:mm:ss Z",
      "EEE, dd MMM yyyy HH:mm:ss zzz",
    ]
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    for fmt in formats {
      df.dateFormat = fmt
      if let d = df.date(from: value) {
        return d
      }
    }
    return nil
  }

  /// Normalizes bare `\n` line endings to `\r\n` as required by RFC 3501 IMAP literals.
  public static func ensureCRLF(_ data: Data) -> Data {
    var out = Data()
    out.reserveCapacity(data.count + 256)
    var prev: UInt8 = 0
    for byte in data {
      if byte == 0x0A && prev != 0x0D {
        out.append(0x0D)
      }
      out.append(byte)
      prev = byte
    }
    return out
  }
}
