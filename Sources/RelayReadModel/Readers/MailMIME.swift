import Foundation

/// A deliberately narrow, offline MIME reader. No rendering engine, URL loading,
/// external attachment directories or Apple plist trailer participate in decoding.
struct MailMIME {
  enum Failure: Error {
    case malformed
    case protectedMessage
  }

  private let deadline: ContinuousClock.Instant
  private var partCount = 0
  private var plain: String?
  private var html: String?

  static func extract(
    _ bytes: Data, messageID: String, sender: String, deadline: ContinuousClock.Instant
  ) throws -> String? {
    var reader = MailMIME(deadline: deadline)
    try reader.checkDeadline()
    guard bytes.count <= 2 * 1024 * 1024, let line = bytes.prefix(16).firstIndex(of: 10) else {
      throw Failure.malformed
    }
    let length = String(decoding: bytes[..<line], as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let body = bytes[(line + 1)...]
    guard let size = Int(length), size > 0, size <= body.count, length.allSatisfy(\.isNumber),
      let message = String(data: body.prefix(size), encoding: .utf8)
    else { throw Failure.malformed }
    let normalized = message.replacingOccurrences(of: "\r\n", with: "\n")
    guard !normalized.contains("\r") else { throw Failure.malformed }
    try reader.visit(normalized[...], depth: 1, identity: (messageID, sender))
    guard let text = reader.plain ?? reader.html else { return nil }
    if text.contains("-----BEGIN PGP") || text.contains("-----BEGIN PKCS7") {
      throw Failure.protectedMessage
    }
    try reader.checkDeadline()
    let cleaned = ReaderPrivacy.clean(text)
    try reader.checkDeadline()
    return cleaned.isEmpty ? nil : cleaned
  }

  private mutating func visit(
    _ part: Substring, depth: Int, identity: (String, String)? = nil, allowBody: Bool = true
  )
    throws
  {
    try checkDeadline()
    partCount += 1
    guard depth <= 8, partCount <= 32, let split = part.range(of: "\n\n"),
      part[..<split.lowerBound].utf8.count <= 65536
    else { throw Failure.malformed }
    let fields = try Self.headers(part[..<split.lowerBound])
    if let (expected, sender) = identity {
      guard let identifier = fields["message-id"], let from = fields["from"],
        identifier.hasPrefix("<"), identifier.hasSuffix(">"), identifier.contains("@"),
        identifier == expected || identifier == "<\(expected)>",
        identifier.dropFirst().dropLast().allSatisfy({ !$0.isWhitespace && $0 != "<" && $0 != ">" }
        ),
        Self.singleSender(from, expected: sender)
      else { throw Failure.malformed }
    }

    let content = fields["content-type"] ?? "text/plain"
    let kind = (content.components(separatedBy: ";").first ?? "").lowercased().trimmingCharacters(
      in: .whitespaces)
    if kind.contains("encrypted") || kind.contains("pkcs7") || kind.contains("pgp")
      || kind.hasPrefix("multipart/signed") || fields["encrypted"] != nil
      || fields["content-class"] != nil
    {
      throw Failure.protectedMessage
    }
    guard allowBody, fields["content-disposition"].map({ $0.lowercased() == "inline" }) ?? true,
      fields["x-apple-content-length"] == nil, !Self.isNamedPart(content)
    else { return }
    let payload = part[split.upperBound...]
    let encoding = fields["content-transfer-encoding"]?.lowercased() ?? "7bit"
    if ["multipart/mixed", "multipart/alternative", "multipart/related"].contains(kind) {
      guard ["7bit", "8bit"].contains(encoding) else { throw Failure.malformed }
      try visitMultipart(payload, kind: kind, content: content, depth: depth)
      return
    }
    guard kind == "text/plain" || kind == "text/html" else { return }
    let charsets = try Self.parameters("charset", in: content)
    guard charsets.count <= 1,
      ["utf-8", "utf8", "us-ascii"].contains(charsets.first?.lowercased() ?? "utf-8")
    else { throw Failure.malformed }
    let decoded = try decode(payload, encoding: encoding)
    guard !decoded.utf8.contains(0) else { throw Failure.malformed }
    if decoded.contains("-----BEGIN PGP") || decoded.contains("-----BEGIN PKCS7") {
      throw Failure.protectedMessage
    }
    if kind == "text/plain" {
      if plain == nil { plain = decoded }
    } else if html == nil, plain == nil {
      html = try visibleText(decoded)
    }
  }

  // A suffix match alone also accepts a different sender followed by the expected mailbox.
  private static func singleSender(_ from: String, expected: String) -> Bool {
    guard expected.split(separator: "@", omittingEmptySubsequences: false).count == 2,
      expected.first != "@", expected.last != "@",
      expected.allSatisfy({ !$0.isWhitespace && !"<>(),;:\\\"".contains($0) })
    else { return false }
    if from == expected { return true }
    let address = "<\(expected)>"
    guard from.hasSuffix(address) else { return false }
    let display = from.dropLast(address.count).trimmingCharacters(in: .whitespaces)
    if display.count >= 2 && display.first == "\"" && display.last == "\"" {
      return !display.dropFirst().dropLast().contains(where: { "\"\\<>".contains($0) })
    }
    return !display.contains(where: { "@<>(),;:\\\"".contains($0) })
  }

  // Treat file names as attachments even when a sender omits Content-Disposition
  // or uses a folded, extended or continued MIME parameter. Never decode that body.
  private static func isNamedPart(_ content: String) -> Bool {
    content.split(separator: ";").dropFirst().contains { parameter in
      let attribute = parameter.prefix { $0 != "=" && $0 != "*" }
        .trimmingCharacters(in: .whitespaces).lowercased()
      // Ignore ambiguous parameter names, including comments around a name.
      return attribute.contains("(") || attribute.contains(")") || attribute == "name"
        || attribute == "filename"
    }
  }

  private func checkDeadline() throws {
    try Task.checkCancellation()
    if ContinuousClock.now >= deadline { throw ReaderError.busy }
  }

  private static func headers(_ block: Substring) throws -> [String: String] {
    var fields: [String: String] = [:]
    let recognized = [
      "content-type", "content-disposition", "content-transfer-encoding", "content-class",
      "message-id", "from", "encrypted", "x-apple-content-length",
    ]
    var current: String?
    for (index, line) in block.split(separator: "\n").enumerated() {
      guard index < 1024, line.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) })
      else { throw Failure.malformed }
      if line.first == " " || line.first == "\t" {
        guard index > 0 else { throw Failure.malformed }
        if let current {
          fields[current, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
        }
        continue
      }
      guard let separator = line.firstIndex(of: ":"), separator != line.startIndex,
        line[..<separator].utf8.allSatisfy({ (33...126).contains($0) })
      else { throw Failure.malformed }
      let name = line[..<separator].lowercased()
      current = nil
      guard recognized.contains(name) else { continue }
      guard fields[name] == nil else { throw Failure.malformed }
      fields[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
      current = name
    }
    return fields
  }

  private static func parameters(_ name: String, in content: String) throws -> [String] {
    try content.split(separator: ";").dropFirst().compactMap { parameter in
      let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2 else { throw Failure.malformed }
      let attribute = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
      var value = pair[1].trimmingCharacters(in: .whitespaces)
      if value.count >= 2, value.first == "\"", value.last == "\"" {
        value = String(value.dropFirst().dropLast())
      }
      guard !value.isEmpty, !value.contains("\""), !value.contains("\\"),
        !attribute.hasPrefix(name + "*")
      else { throw Failure.malformed }
      return attribute == name ? value : nil
    }
  }

  private mutating func visitMultipart(
    _ body: Substring, kind: String, content: String, depth: Int
  ) throws {
    let boundaries = try Self.parameters("boundary", in: content)
    guard boundaries.count == 1, let boundary = boundaries.first,
      (1...70).contains(boundary.utf8.count), boundary.last != " ",
      boundary.utf8.allSatisfy({ (32...126).contains($0) })
    else { throw Failure.malformed }
    // Related parts beyond the root are resources. An explicit start may point
    // elsewhere, so don't guess which part is the root in that case.
    if kind == "multipart/related", try !Self.parameters("start", in: content).isEmpty { return }
    let marker = "--" + boundary
    var first = true
    var start: String.Index?
    var current = body.startIndex
    while current < body.endIndex {
      try checkDeadline()
      let end = body[current...].firstIndex(of: "\n") ?? body.endIndex
      let next = end == body.endIndex ? end : body.index(after: end)
      var line = body[current..<end]
      if line.hasPrefix(marker) {
        while line.last == " " || line.last == "\t" { line = line.dropLast() }
        guard line == marker || line == marker + "--" else { throw Failure.malformed }
        if let start {
          // A mixed message's next part is not a replacement for its HTML body.
          // Only multipart/alternative offers equivalent representations.
          let allowBody =
            kind == "multipart/alternative"
            || (kind == "multipart/related" ? first : plain == nil && html == nil)
          try visit(body[start..<current], depth: depth + 1, allowBody: allowBody)
          first = false
        }
        if line == marker + "--" { return }
        start = next
      }
      current = next
    }
    throw Failure.malformed
  }

  private func decode(_ payload: Substring, encoding: String) throws -> String {
    switch encoding {
    case "7bit", "8bit":
      return String(payload)
    case "base64":
      let compact = payload.filter { !$0.isWhitespace }
      guard let data = Data(base64Encoded: compact), let text = String(data: data, encoding: .utf8)
      else { throw Failure.malformed }
      return text
    case "quoted-printable":
      var input = payload.utf8.makeIterator()
      var output: [UInt8] = []
      while let byte = input.next() {
        if output.count.isMultiple(of: 8192) { try checkDeadline() }
        if byte != 61 {
          output.append(byte)
          continue
        }
        guard let first = input.next() else { throw Failure.malformed }
        if first == 10 { continue }
        guard let last = input.next(),
          let high = Self.hex(first), let low = Self.hex(last)
        else { throw Failure.malformed }
        output.append(high * 16 + low)
      }
      guard let text = String(bytes: output, encoding: .utf8) else { throw Failure.malformed }
      return text
    default:
      throw Failure.malformed
    }
  }

  private static func hex(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 48...57: byte - 48
    case 65...70: byte - 55
    case 97...102: byte - 87
    default: nil
    }
  }
}

extension MailMIME {
  /// Only read text. Ignore attributes, hidden subtrees and executable content.
  private func visibleText(_ html: String) throws -> String {
    var remaining = html[...]
    var result = ""
    var hiddenTag: String?
    var nesting = 0
    let hidden = ["head", "object", "template", "svg", "noscript", "canvas", "title"]
    let raw = ["script", "style", "iframe"]
    let empty = ["img", "br", "hr", "input", "link", "area", "meta", "source", "wbr", "base"]
    let inline = ["span", "a", "b", "i", "s", "em", "strong", "font", "u", "small", "sup", "sub"]
    while let start = remaining.firstIndex(of: "<") {
      try checkDeadline()
      if hiddenTag == nil { result += remaining[..<start] }
      remaining = remaining[start...]
      if remaining.hasPrefix("<!--") {
        guard let end = remaining.range(of: "-->") else { throw Failure.malformed }
        remaining = remaining[end.upperBound...]
        continue
      }
      let tag = try Self.takeTag(&remaining)
      let closing = tag.hasPrefix("/")
      let token = closing ? tag.dropFirst() : tag
      let name = token.prefix { !$0.isWhitespace && $0 != "/" }.lowercased()
      guard !name.isEmpty else { throw Failure.malformed }
      if !closing && raw.contains(name) {
        guard let close = remaining.range(of: "</\(name)>", options: .caseInsensitive) else {
          throw Failure.malformed
        }
        // A stylesheet can hide arbitrary elements. Avoid interpreting its selectors.
        if name == "style", Self.concealed(remaining[..<close.lowerBound], stylesheet: true) {
          throw Failure.malformed
        }
        remaining = remaining[close.upperBound...]
        continue
      }
      if let blocked = hiddenTag {
        if name == blocked {
          nesting += closing ? -1 : 1
          if nesting == 0 { hiddenTag = nil }
        }
        continue
      }
      if !closing && !empty.contains(name) && (hidden.contains(name) || Self.concealed(token)) {
        hiddenTag = name
        nesting = 1
      } else if !inline.contains(name) {
        result += " "
      }
    }
    guard hiddenTag == nil else { throw Failure.malformed }
    result += remaining
    let text = result.replacingOccurrences(of: "&nbsp;", with: " ")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&apos;", with: "'")
    return try decodeNumbers(text)
  }

  // Decode before checking for sensitive text, without interpreting tags or fetching URLs.
  private func decodeNumbers(_ text: String) throws -> String {
    var rest = text[...]
    var result = ""
    var count = 0
    while let start = rest.range(of: "&#") {
      try checkDeadline()
      count += 1
      let number = rest[start.upperBound...].prefix(10)
      guard count <= 8192, let end = number.firstIndex(of: ";") else { throw Failure.malformed }
      let hex = number.first == "x" || number.first == "X"
      let digits = number[..<end].dropFirst(hex ? 1 : 0)
      guard digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: hex ? 16 : 10),
        let character = Unicode.Scalar(value), value != 0
      else { throw Failure.malformed }
      result += rest[..<start.lowerBound]
      result.unicodeScalars.append(character)
      rest = rest[rest.index(after: end)...]
    }
    result += rest
    guard !result.contains("&#") else { throw Failure.malformed }
    return result
  }

  private static func takeTag(_ remaining: inout Substring) throws -> Substring {
    var quoted: Character?
    for index in remaining.indices.prefix(8192) {
      let char = remaining[index]
      if let quote = quoted {
        if quote == char { quoted = nil }
      } else if char == "\"" || char == "'" {
        quoted = char
      } else if char == ">" {
        let tag = remaining[..<index].dropFirst()
        remaining = remaining[remaining.index(after: index)...]
        return tag
      }
    }
    throw Failure.malformed
  }

  private static func concealed(_ token: Substring, stylesheet: Bool = false) -> Bool {
    let lower = token.lowercased()
    if !stylesheet
      && lower.split(whereSeparator: \.isWhitespace).contains(where: {
        $0 == "hidden" || $0.hasPrefix("hidden=")
          || $0.hasPrefix("aria-hidden=") && $0.contains("true")
      })
    {
      return true
    }
    let flat = lower.filter { !$0.isWhitespace }
    // Attribute spacing, CSS comments and character references can disguise
    // hiding rules. Leave ambiguous styled content out of the offline result.
    if flat.contains("aria-hidden=") && flat.contains("true") { return true }
    if stylesheet || flat.contains("style=") {
      if flat.contains("/*") || flat.contains("\\") || flat.contains("&#") { return true }
    }
    return [
      "display:none", "content-visibility:hidden", "visibility:collapse", "visibility:hidden",
      "opacity:0", "font-size:0",
      "mso-hide:all",
    ]
    .contains(where: { flat.contains($0) })
  }
}
