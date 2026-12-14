import Foundation

struct TOMLValueDecoder {
  static func decodeStringValue(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("\"\"\"") && trimmed.hasSuffix("\"\"\"") && trimmed.count >= 6 {
      var body = String(trimmed.dropFirst(3).dropLast(3))
      if body.hasPrefix("\n") { body.removeFirst() }
      return unescapeBasicString(body)
    }
    if trimmed.hasPrefix("'''") && trimmed.hasSuffix("'''") && trimmed.count >= 6 {
      var body = String(trimmed.dropFirst(3).dropLast(3))
      if body.hasPrefix("\n") { body.removeFirst() }
      return body
    }
    if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2 {
      return unescapeBasicString(String(trimmed.dropFirst().dropLast()))
    }
    if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2 {
      return String(trimmed.dropFirst().dropLast())
    }
    return nil
  }

  static func decodeStringArray(_ raw: String) -> [String]? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
    let inner = String(trimmed.dropFirst().dropLast())
    var items: [String] = []
    var cursor = inner.startIndex

    while cursor < inner.endIndex {
      cursor = skipWhitespaceAndComments(in: inner, from: cursor)
      if cursor >= inner.endIndex { break }
      if inner[cursor] == "," {
        cursor = inner.index(after: cursor)
        continue
      }
      let (token, nextIndex) = extractElement(in: inner, from: cursor, stopAt: [","])
      guard let decoded = decodeStringValue(token) else { return nil }
      items.append(decoded)
      cursor = skipWhitespaceAndComments(in: inner, from: nextIndex)
      if cursor < inner.endIndex {
        guard inner[cursor] == "," else { return nil }
        cursor = inner.index(after: cursor)
      }
    }
    return items
  }

  static func decodeInlineTable(_ raw: String) -> [String: String]? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return nil }
    let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(
      in: .whitespacesAndNewlines)
    if inner.isEmpty { return [:] }
    var result: [String: String] = [:]
    var cursor = inner.startIndex
    while cursor < inner.endIndex {
      cursor = TOMLScanner.skipSpaces(in: inner, from: cursor)
      if cursor >= inner.endIndex { break }
      if inner[cursor] == "," {
        cursor = inner.index(after: cursor)
        continue
      }
      guard let eqIdx = inner[cursor...].firstIndex(of: "=") else { return nil }
      let rawKey = String(inner[cursor..<eqIdx]).trimmingCharacters(in: .whitespaces)
      let key = decodeStringValue(rawKey) ?? rawKey
      cursor = TOMLScanner.skipSpaces(in: inner, from: inner.index(after: eqIdx))
      let (valToken, nextIdx) = extractElement(in: inner, from: cursor, stopAt: [","])
      result[key] = valToken
      cursor = TOMLScanner.skipSpaces(in: inner, from: nextIdx)
      if cursor < inner.endIndex {
        guard inner[cursor] == "," else { return nil }
        cursor = inner.index(after: cursor)
      }
    }
    return result
  }

  static func encodeBasicString(_ value: String) -> String {
    var escaped = "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"": escaped.append("\\\"")
      case "\\": escaped.append("\\\\")
      case "\n": escaped.append("\\n")
      case "\r": escaped.append("\\r")
      case "\t": escaped.append("\\t")
      default: escaped.unicodeScalars.append(scalar)
      }
    }
    escaped.append("\"")
    return escaped
  }

  private static func skipWhitespaceAndComments(in text: String, from index: String.Index)
    -> String.Index
  {
    var idx = index
    while idx < text.endIndex {
      let c = text[idx]
      if c == " " || c == "\t" || c == "\n" || c == "\r" {
        idx = text.index(after: idx)
      } else if c == "#" {
        while idx < text.endIndex && text[idx] != "\n" { idx = text.index(after: idx) }
      } else {
        break
      }
    }
    return idx
  }

  private static func extractElement(
    in text: String,
    from start: String.Index,
    stopAt: Set<Character>
  ) -> (String, String.Index) {
    var idx = start
    var inBasic = false
    var inLiteral = false
    var escaped = false
    var depth = 0
    while idx < text.endIndex {
      let ch = text[idx]
      if inBasic {
        if escaped {
          escaped = false
        } else if ch == "\\" {
          escaped = true
        } else if ch == "\"" {
          inBasic = false
        }
        idx = text.index(after: idx)
        continue
      }
      if inLiteral {
        if ch == "'" { inLiteral = false }
        idx = text.index(after: idx)
        continue
      }
      if ch == "\"" {
        inBasic = true
      } else if ch == "'" {
        inLiteral = true
      } else if ch == "[" || ch == "{" {
        depth += 1
      } else if ch == "]" || ch == "}" {
        if depth == 0 { break }
        depth -= 1
      } else if depth == 0 && stopAt.contains(ch) {
        break
      }
      idx = text.index(after: idx)
    }
    return (String(text[start..<idx]).trimmingCharacters(in: .whitespacesAndNewlines), idx)
  }

  private static func unescapeBasicString(_ body: String) -> String? {
    var result = ""
    var idx = body.startIndex
    while idx < body.endIndex {
      let ch = body[idx]
      idx = body.index(after: idx)
      if ch != "\\" {
        result.append(ch)
        continue
      }
      guard idx < body.endIndex else { return nil }
      let esc = body[idx]
      idx = body.index(after: idx)
      switch esc {
      case "\"": result.append("\"")
      case "\\": result.append("\\")
      case "n": result.append("\n")
      case "r": result.append("\r")
      case "t": result.append("\t")
      case "b": result.append("\u{0008}")
      case "f": result.append("\u{000C}")
      default: result.append(esc)
      }
    }
    return result
  }
}
