import Foundation

public enum TOMLEditorError: Error, Equatable, Sendable, LocalizedError {
  case malformedTOML(line: Int, reason: String)

  public var errorDescription: String? {
    switch self {
    case .malformedTOML(let line, let reason):
      return "Malformed TOML at line \(line): \(reason)"
    }
  }
}

struct TOMLKeyValue {
  let path: [String]
  let rawValue: String
  let lineIndex: Int
  let endLineIndex: Int
}

struct TOMLSection {
  let headerPath: [String]?
  let isArrayTable: Bool
  let startLine: Int
  var endLine: Int
  var keyValues: [TOMLKeyValue]
}

struct TOMLDocument {
  let lines: [String]
  let lineEnding: String
  let hadTrailingNewline: Bool
  let sections: [TOMLSection]
}

struct TOMLScanner {
  static func parseDocument(_ content: String) throws -> TOMLDocument {
    let lineEnding = content.contains("\r\n") ? "\r\n" : "\n"
    let hadTrailingNewline = content.hasSuffix("\n")
    var normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
    if hadTrailingNewline { normalized.removeLast() }
    let lines =
      normalized.isEmpty && !hadTrailingNewline
      ? []
      : normalized.components(separatedBy: "\n")

    var sections: [TOMLSection] = [
      TOMLSection(headerPath: nil, isArrayTable: false, startLine: 0, endLine: -1, keyValues: [])
    ]

    var index = 0
    while index < lines.count {
      let line = lines[index]
      let trimmed = trimLeadingSpaces(line)

      if trimmed.isEmpty || trimmed.hasPrefix("#") {
        sections[sections.count - 1].endLine = index
        index += 1
        continue
      }

      if trimmed.hasPrefix("[") {
        let (path, isArray) = try parseHeader(trimmed, lineNumber: index + 1)
        sections.append(
          TOMLSection(
            headerPath: path,
            isArrayTable: isArray,
            startLine: index,
            endLine: index,
            keyValues: []
          )
        )
        index += 1
        continue
      }

      let (keyPath, valueStart) = try parseKeyAndEquals(line, lineNumber: index + 1)
      let (rawValue, endIndex) = try consumeValue(
        lines: lines,
        startIndex: index,
        valueSlice: String(line[valueStart...])
      )
      sections[sections.count - 1].keyValues.append(
        TOMLKeyValue(path: keyPath, rawValue: rawValue, lineIndex: index, endLineIndex: endIndex)
      )
      sections[sections.count - 1].endLine = endIndex
      index = endIndex + 1
    }

    return TOMLDocument(
      lines: lines,
      lineEnding: lineEnding,
      hadTrailingNewline: hadTrailingNewline,
      sections: sections
    )
  }

  private static func parseHeader(_ trimmed: String, lineNumber: Int) throws -> ([String], Bool) {
    let isArray = trimmed.hasPrefix("[[")
    var cursor = trimmed.index(trimmed.startIndex, offsetBy: isArray ? 2 : 1)
    let path = try parseKeyPath(
      in: trimmed, cursor: &cursor, stopChars: ["]"], lineNumber: lineNumber)
    cursor = skipSpaces(in: trimmed, from: cursor)

    if isArray {
      guard trimmed[cursor...].hasPrefix("]]") else {
        throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Unclosed array table header")
      }
      cursor = trimmed.index(cursor, offsetBy: 2)
    } else {
      guard cursor < trimmed.endIndex && trimmed[cursor] == "]" else {
        throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Unclosed table header")
      }
      cursor = trimmed.index(after: cursor)
    }

    let rest = skipSpaces(in: trimmed, from: cursor)
    if rest < trimmed.endIndex && trimmed[rest] != "#" {
      throw TOMLEditorError.malformedTOML(
        line: lineNumber, reason: "Unexpected text after table header")
    }
    return (path, isArray)
  }

  private static func parseKeyAndEquals(_ line: String, lineNumber: Int) throws -> (
    [String], String.Index
  ) {
    var cursor = skipSpaces(in: line, from: line.startIndex)
    let path = try parseKeyPath(in: line, cursor: &cursor, stopChars: ["="], lineNumber: lineNumber)
    cursor = skipSpaces(in: line, from: cursor)
    guard cursor < line.endIndex && line[cursor] == "=" else {
      throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Expected '=' after key")
    }
    cursor = skipSpaces(in: line, from: line.index(after: cursor))
    guard cursor < line.endIndex && line[cursor] != "#" else {
      throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Missing value after '='")
    }
    return (path, cursor)
  }

  private static func parseKeyPath(
    in text: String,
    cursor: inout String.Index,
    stopChars: Set<Character>,
    lineNumber: Int
  ) throws -> [String] {
    var segments: [String] = []
    while true {
      cursor = skipSpaces(in: text, from: cursor)
      guard cursor < text.endIndex else {
        throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Unexpected end of key path")
      }
      let ch = text[cursor]
      if ch == "\"" || ch == "'" {
        segments.append(
          try scanQuotedKey(in: text, cursor: &cursor, quote: ch, lineNumber: lineNumber))
      } else {
        let start = cursor
        while cursor < text.endIndex {
          let c = text[cursor]
          if c == "." || c == " " || c == "\t" || stopChars.contains(c) { break }
          guard c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") else {
            throw TOMLEditorError.malformedTOML(
              line: lineNumber, reason: "Invalid character '\(c)' in key")
          }
          cursor = text.index(after: cursor)
        }
        let seg = String(text[start..<cursor])
        guard !seg.isEmpty else {
          throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Empty key segment")
        }
        segments.append(seg)
      }

      cursor = skipSpaces(in: text, from: cursor)
      if cursor < text.endIndex && text[cursor] == "." {
        cursor = text.index(after: cursor)
        continue
      }
      break
    }
    return segments
  }

  private static func scanQuotedKey(
    in text: String,
    cursor: inout String.Index,
    quote: Character,
    lineNumber: Int
  ) throws -> String {
    cursor = text.index(after: cursor)
    var out = ""
    var escaped = false
    while cursor < text.endIndex {
      let ch = text[cursor]
      cursor = text.index(after: cursor)
      if escaped {
        out.append(ch)
        escaped = false
      } else if ch == "\\" && quote == "\"" {
        escaped = true
      } else if ch == quote {
        return out
      } else {
        out.append(ch)
      }
    }
    throw TOMLEditorError.malformedTOML(line: lineNumber, reason: "Unterminated quoted key")
  }
}

extension TOMLScanner {
  private static func consumeValue(
    lines: [String],
    startIndex: Int,
    valueSlice: String
  ) throws -> (String, Int) {
    let trimmed = trimLeadingSpaces(valueSlice)
    if trimmed.hasPrefix("\"\"\"") || trimmed.hasPrefix("'''") {
      return try consumeMultilineString(
        lines: lines,
        startIndex: startIndex,
        initialSlice: trimmed,
        delimiter: String(trimmed.prefix(3))
      )
    }

    var bracketDepth = 0
    var braceDepth = 0
    var inBasic = false
    var inLiteral = false
    var escaped = false
    var closedTopContainer = false
    var closedQuotedScalar = false
    var collected = ""
    var idx = startIndex

    while idx < lines.count {
      let segment = idx == startIndex ? trimmed : lines[idx]
      if idx > startIndex { collected.append("\n") }

      for ch in segment {
        if inBasic {
          collected.append(ch)
          if escaped {
            escaped = false
          } else if ch == "\\" {
            escaped = true
          } else if ch == "\"" {
            inBasic = false
            if bracketDepth == 0 && braceDepth == 0 { closedQuotedScalar = true }
          }
          continue
        }
        if inLiteral {
          collected.append(ch)
          if ch == "'" {
            inLiteral = false
            if bracketDepth == 0 && braceDepth == 0 { closedQuotedScalar = true }
          }
          continue
        }
        if ch == "#" { break }
        if (closedTopContainer || closedQuotedScalar) && ch != " " && ch != "\t" {
          throw TOMLEditorError.malformedTOML(
            line: idx + 1, reason: "Unexpected trailing characters after value")
        }
        collected.append(ch)
        if ch == "\"" {
          inBasic = true
        } else if ch == "'" {
          inLiteral = true
        } else if ch == "[" {
          bracketDepth += 1
        } else if ch == "]" {
          bracketDepth -= 1
          if bracketDepth < 0 {
            throw TOMLEditorError.malformedTOML(line: idx + 1, reason: "Unmatched ']'")
          }
          if bracketDepth == 0 && braceDepth == 0 { closedTopContainer = true }
        } else if ch == "{" {
          braceDepth += 1
        } else if ch == "}" {
          braceDepth -= 1
          if braceDepth < 0 {
            throw TOMLEditorError.malformedTOML(line: idx + 1, reason: "Unmatched '}'")
          }
          if bracketDepth == 0 && braceDepth == 0 { closedTopContainer = true }
        }
      }

      if inBasic || inLiteral {
        throw TOMLEditorError.malformedTOML(line: idx + 1, reason: "Unterminated string literal")
      }
      if bracketDepth == 0 && braceDepth == 0 {
        let stripped = collected.trimmingCharacters(in: .whitespaces)
        guard !stripped.isEmpty else {
          throw TOMLEditorError.malformedTOML(line: idx + 1, reason: "Empty value")
        }
        return (stripped, idx)
      }
      idx += 1
    }

    throw TOMLEditorError.malformedTOML(
      line: startIndex + 1, reason: "Unterminated array or inline table")
  }

  private static func consumeMultilineString(
    lines: [String],
    startIndex: Int,
    initialSlice: String,
    delimiter: String
  ) throws -> (String, Int) {
    var collected = delimiter
    var rest = String(initialSlice.dropFirst(3))
    var idx = startIndex
    while true {
      if let closeRange = findClosingMultiline(in: rest, delimiter: delimiter) {
        collected.append(String(rest[..<closeRange.upperBound]))
        let trailing = String(rest[closeRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        if !trailing.isEmpty && !trailing.hasPrefix("#") {
          throw TOMLEditorError.malformedTOML(
            line: idx + 1, reason: "Unexpected trailing characters")
        }
        return (collected, idx)
      }
      collected.append(rest)
      idx += 1
      guard idx < lines.count else {
        throw TOMLEditorError.malformedTOML(
          line: startIndex + 1, reason: "Unterminated multiline string")
      }
      collected.append("\n")
      rest = lines[idx]
    }
  }

  private static func findClosingMultiline(in text: String, delimiter: String) -> Range<
    String.Index
  >? {
    let isBasic = delimiter == "\"\"\""
    var cursor = text.startIndex
    var escaped = false
    while cursor < text.endIndex {
      if isBasic && escaped {
        escaped = false
        cursor = text.index(after: cursor)
        continue
      }
      if isBasic && text[cursor] == "\\" {
        escaped = true
        cursor = text.index(after: cursor)
        continue
      }
      if text[cursor...].hasPrefix(delimiter) {
        return cursor..<text.index(cursor, offsetBy: 3)
      }
      cursor = text.index(after: cursor)
    }
    return nil
  }

  static func trimLeadingSpaces(_ string: String) -> String {
    var idx = string.startIndex
    while idx < string.endIndex && (string[idx] == " " || string[idx] == "\t") {
      idx = string.index(after: idx)
    }
    return String(string[idx...])
  }

  static func skipSpaces(in text: String, from index: String.Index) -> String.Index {
    var idx = index
    while idx < text.endIndex && (text[idx] == " " || text[idx] == "\t") {
      idx = text.index(after: idx)
    }
    return idx
  }
}
