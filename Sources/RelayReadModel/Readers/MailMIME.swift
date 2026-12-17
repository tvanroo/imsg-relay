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
    guard bytes.count <= 2 * 1024 * 1024, let line = bytes.prefix(16).firstIndex(of: 10) else {
      throw Failure.malformed
    }
    let length = String(decoding: bytes[..<line], as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let body = bytes[(line + 1)...]
    guard let size = Int(length), size > 0, size <= body.count, length.allSatisfy(\.isNumber),
      let message = String(data: body.prefix(size), encoding: .utf8)
    else { throw Failure.malformed }
    var reader = MailMIME(deadline: deadline)
    let normalized = message.replacingOccurrences(of: "\r\n", with: "\n")
    guard !normalized.contains("\r") else { throw Failure.malformed }
    try reader.visit(normalized[...], depth: 1, identity: (messageID, sender))
    guard let text = reader.plain ?? reader.html else { return nil }
    let cleaned = ReaderPrivacy.clean(text)
    return cleaned.isEmpty ? nil : cleaned
  }

  private mutating func visit(_ part: Substring, depth: Int, identity: (String, String)? = nil)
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
        from == sender || from.hasSuffix("<\(sender)>") && from.filter({ $0 == "<" }).count == 1
      else { throw Failure.malformed }
    }

    let content = fields["content-type"] ?? "text/plain"
    let kind = (content.components(separatedBy: ";").first ?? "").lowercased().trimmingCharacters(
      in: .whitespaces)
    if kind.contains("encrypted") || kind.contains("pkcs7") || kind.contains("pgp")
      || kind == "multipart/signed" || fields["encrypted"] != nil || fields["content-class"] != nil
    {
      throw Failure.protectedMessage
    }
    guard fields["content-disposition"].map({ $0.lowercased() == "inline" }) ?? true,
      !Self.isNamedPart(content)
    else { return }
    let payload = part[split.upperBound...]
    let encoding = fields["content-transfer-encoding"]?.lowercased() ?? "7bit"
    if ["multipart/mixed", "multipart/alternative", "multipart/related"].contains(kind) {
      guard ["7bit", "8bit"].contains(encoding) else { throw Failure.malformed }
      try visitMultipart(payload, content: content, depth: depth)
      return
    }
    guard kind == "text/plain" || kind == "text/html" else { return }
    let decoded = try Self.decode(payload, encoding: encoding)
    if decoded.contains("-----BEGIN PGP") || decoded.contains("-----BEGIN PKCS7") {
      throw Failure.protectedMessage
    }
    if kind == "text/plain" {
      if plain == nil { plain = decoded }
    } else if html == nil, plain == nil {
      html = try visibleText(decoded)
    }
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
      "message-id", "from", "encrypted",
    ]
    var current: String?
    for line in block.split(separator: "\n") {
      if line.first == " " || line.first == "\t" {
        if let current {
          fields[current, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
        }
        continue
      }
      guard let separator = line.firstIndex(of: ":") else { throw Failure.malformed }
      let name = line[..<separator].lowercased()
      current = nil
      guard recognized.contains(name) else { continue }
      guard fields[name] == nil else { throw Failure.malformed }
      fields[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
      current = name
    }
    return fields
  }

  private mutating func visitMultipart(_ body: Substring, content: String, depth: Int) throws {
    let boundaries = content.split(separator: ";").dropFirst().compactMap { parameter -> String? in
      let pair = parameter.split(separator: "=", maxSplits: 1)
      guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary"
      else { return nil }
      return pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(
        in: CharacterSet(charactersIn: "\""))
    }
    guard boundaries.count == 1, let boundary = boundaries.first,
      (1...70).contains(boundary.utf8.count)
    else {
      throw Failure.malformed
    }
    let marker = "--" + boundary
    var start: String.Index?
    var current = body.startIndex
    while current < body.endIndex {
      try checkDeadline()
      let end = body[current...].firstIndex(of: "\n") ?? body.endIndex
      let next = end == body.endIndex ? end : body.index(after: end)
      let line = body[current..<end]
      if line == marker || line == marker + "--" {
        if let start {
          try visit(body[start..<current], depth: depth + 1)
        }
        if line == marker + "--" { return }
        start = next
      }
      current = next
    }
    throw Failure.malformed
  }

  private static func decode(_ payload: Substring, encoding: String) throws -> String {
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
        if byte != 61 {
          output.append(byte)
          continue
        }
        guard let first = input.next() else { throw Failure.malformed }
        if first == 10 { continue }
        guard let last = input.next(),
          let value = UInt8(String(decoding: [first, last], as: UTF8.self), radix: 16)
        else { throw Failure.malformed }
        output.append(value)
      }
      guard let text = String(bytes: output, encoding: .utf8) else { throw Failure.malformed }
      return text
    default:
      throw Failure.malformed
    }
  }

  /// Scan tags as text. Ignore all attributes and skip executable/non-visible subtrees.
  private func visibleText(_ html: String) throws -> String {
    var remaining = html[...]
    var result = ""
    let hidden = ["script", "style", "head", "iframe", "object", "template", "svg", "noscript"]
    while let start = remaining.firstIndex(of: "<") {
      try checkDeadline()
      result += remaining[..<start]
      result += " "
      remaining = remaining[start...]
      if remaining.hasPrefix("<!--") {
        guard let end = remaining.range(of: "-->") else { throw Failure.malformed }
        remaining = remaining[end.upperBound...]
        continue
      }
      var quoted: Character?
      var end: String.Index?
      for index in remaining.indices {
        let char = remaining[index]
        if let quote = quoted {
          if quote == char { quoted = nil }
        } else if char == "\"" || char == "'" {
          quoted = char
        } else if char == ">" {
          end = index
          break
        }
      }
      guard let end else { throw Failure.malformed }
      let name = remaining[..<end].dropFirst().prefix { !$0.isWhitespace && $0 != "/" }.lowercased()
      remaining = remaining[remaining.index(after: end)...]
      if hidden.contains(name) {
        guard let close = remaining.range(of: "</\(name)>", options: .caseInsensitive) else {
          throw Failure.malformed
        }
        remaining = remaining[close.upperBound...]
      }
    }
    result += remaining
    return result.replacingOccurrences(of: "&nbsp;", with: " ")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&quot;", with: "\"")
  }
}
