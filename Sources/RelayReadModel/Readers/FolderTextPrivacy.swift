import Foundation

/// Shared by plain text, Markdown and PDF extracts. Never resolve a target, even
/// to decide whether it points inside a selected folder.
enum FolderTextPrivacy {
  static func clean(_ text: String, file: URL, deadline: ContinuousClock.Instant) throws -> String {
    try check(deadline)
    // Run the whole-field secret check before removing anything. Its compatibility
    // normalization also handles full-width separators and invisible characters.
    let safe = ReaderPrivacy.clean(text)
    try check(deadline)
    guard !safe.isEmpty, safe.utf8.count <= 2 << 20 else { return "" }
    let path = file.path.precomposedStringWithCompatibilityMapping
    let visible = safe.replacingOccurrences(of: path, with: " ", options: .literal)
    let normalized = try separators(visible, deadline: deadline)
    var scanner = Scanner(input: Array(normalized.unicodeScalars), deadline: deadline)
    let result = try scanner.filter()
    try check(deadline)
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ReaderError.busy }
  }

  // Only decode separators. A stray '%' elsewhere must not defeat detection,
  // and decoded link text must never be returned in place of ordinary prose.
  private static func separators(_ text: String, deadline: ContinuousClock.Instant) throws -> String
  {
    guard text.contains("%") || text.contains("&") else { return text }
    let pattern = #"%(?:25)*(?:2f|5c)|&(?:sol|bsol|#0*(?:47|92)|#x0*(?:2f|5c));"#
    let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    let source = text as NSString
    var result = ""
    var start = 0
    regex.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) {
      match, _, stop in
      guard !Task.isCancelled, ContinuousClock.now < deadline else {
        stop.pointee = true
        return
      }
      guard let range = match?.range else { return }
      result += source.substring(with: NSRange(location: start, length: range.location - start))
      result += "/"
      start = NSMaxRange(range)
    }
    try check(deadline)
    return result + source.substring(from: start)
  }

  private struct Scanner {
    let input: [Unicode.Scalar]
    let deadline: ContinuousClock.Instant
    var index = 0
    var output: [Unicode.Scalar] = []
    var token = 0

    var current: Unicode.Scalar { input[index] }
    var next: Unicode.Scalar? { index + 1 < input.count ? input[index + 1] : nil }
    var newline: Bool { CharacterSet.newlines.contains(current) }

    mutating func advance() throws {
      index += 1
      if index.isMultiple(of: 4096) { try check(deadline) }
    }

    var pathMarker: Bool {
      if current == ":" {
        guard let next, !next.properties.isWhitespace else { return false }
        return ["file", "obsidian", "smb", "afp"].contains { scheme in
          let suffix = String(String.UnicodeScalarView(output.suffix(scheme.count)))
          return suffix.lowercased() == scheme
        }
      }
      if current == "/", output.last?.properties.isWhitespace == true,
        next?.properties.isWhitespace == true
      {
        return false
      }
      return current == "/" || current == "\\" || current == "∕" || current == "⁄"
    }

    mutating func filter() throws -> String {
      var quote: Unicode.Scalar?
      while index < input.count {
        if current == "[", next == "[" {
          if output.last == "!" { output.removeLast() }
          try skipWikiLink()
        } else if current == "]", next == "(" {
          output.append(current)
          try skipDestination()
        } else if current == "]", next == ":" {
          output.append(current)
          while index < input.count, !newline { try advance() }
        } else if current == "<", next?.properties.isAlphabetic == true || next == "/" {
          // Drop HTML tags with local src or href attributes, including bare filenames.
          try skipPath(until: ">")
        } else if pathMarker {
          // Discard both sides of a separator, including URI schemes, home
          // directories, drive letters and any leading relative components.
          output.removeLast(output.count - token)
          try skipPath(until: quote)
        } else {
          if newline { quote = nil }
          if let end = quote {
            if current == end { quote = nil }
          } else if current == "\"" || current == "\u{60}" || current == "<"
            || (current == "'" && (output.count == token || output.last == "="))
          {
            quote = current == "<" ? ">" : current
            token = output.count
          }
          output.append(current)
          if quote == nil,
            current.properties.isWhitespace || ",;(){}[]".unicodeScalars.contains(current)
          {
            token = output.count
          }
          try advance()
          continue
        }
        quote = nil
        token = output.count
      }
      return String(String.UnicodeScalarView(output))
    }

    mutating func skipWikiLink() throws {
      while index < input.count, !newline {
        if current == "]", next == "]" {
          try advance()
          try advance()
          return
        }
        try advance()
      }
    }

    mutating func skipDestination() throws {
      try advance()
      var depth = 0
      while index < input.count, !newline {
        if current == "(" { depth += 1 }
        if current == ")" { depth -= 1 }
        if current == "\\", next != nil { try advance() }
        try advance()
        if depth == 0 { return }
      }
    }

    mutating func skipPath(until quote: Unicode.Scalar?) throws {
      var hasSuffix = false
      var depth = 0
      while index < input.count, !newline {
        if let quote {
          if current == quote {
            try advance()
            return
          }
        } else {
          if current == "/" || current == "\\" { hasSuffix = false }
          if current == ".", next != "." { hasSuffix = true }
          if current == "(" { depth += 1 }
          if depth == 0, ",;)]}".unicodeScalars.contains(current) { return }
          if current == ")" { depth -= 1 }
          // Unquoted names can contain spaces. If there is no visible
          // extension, continue to a delimiter instead of exposing a tail.
          if hasSuffix && current.properties.isWhitespace { return }
        }
        try advance()
      }
    }
  }
}
