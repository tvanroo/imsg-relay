import Foundation

struct StrictJSONParser {
  private static let maxDepth = 64
  private let bytes: [UInt8]
  private let rejectDuplicateKeys: Bool
  private var index: Int = 0

  init(bytes: [UInt8], rejectDuplicateKeys: Bool) {
    self.bytes = bytes
    self.rejectDuplicateKeys = rejectDuplicateKeys
  }

  mutating func parseRoot() throws -> MCPJSONValue {
    skipWhitespace()
    guard index < bytes.count else {
      throw MCPJSONParseError.malformedJSON
    }
    let value = try parseValue(depth: 0)
    skipWhitespace()
    guard index == bytes.count else {
      throw MCPJSONParseError.malformedJSON
    }
    return value
  }

  private mutating func parseValue(depth: Int) throws -> MCPJSONValue {
    guard depth <= Self.maxDepth else {
      throw MCPJSONParseError.maxDepthExceeded
    }
    skipWhitespace()
    guard let byte = peek() else {
      throw MCPJSONParseError.malformedJSON
    }
    switch byte {
    case UInt8(ascii: "{"):
      return try parseObject(depth: depth + 1)
    case UInt8(ascii: "["):
      return try parseArray(depth: depth + 1)
    case UInt8(ascii: "\""):
      return .string(try parseString())
    case UInt8(ascii: "t"):
      try expectLiteral([
        UInt8(ascii: "t"), UInt8(ascii: "r"), UInt8(ascii: "u"), UInt8(ascii: "e"),
      ])
      return .bool(true)
    case UInt8(ascii: "f"):
      try expectLiteral([
        UInt8(ascii: "f"), UInt8(ascii: "a"), UInt8(ascii: "l"), UInt8(ascii: "s"),
        UInt8(ascii: "e"),
      ])
      return .bool(false)
    case UInt8(ascii: "n"):
      try expectLiteral([
        UInt8(ascii: "n"), UInt8(ascii: "u"), UInt8(ascii: "l"), UInt8(ascii: "l"),
      ])
      return .null
    case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
      return try parseNumber()
    default:
      throw MCPJSONParseError.malformedJSON
    }
  }

  private mutating func parseObject(depth: Int) throws -> MCPJSONValue {
    guard depth <= Self.maxDepth else {
      throw MCPJSONParseError.maxDepthExceeded
    }
    index += 1
    skipWhitespace()
    if peek() == UInt8(ascii: "}") {
      index += 1
      return .object([:])
    }

    var dict: [String: MCPJSONValue] = [:]
    while true {
      skipWhitespace()
      guard peek() == UInt8(ascii: "\"") else {
        throw MCPJSONParseError.malformedJSON
      }
      let key = try parseString()
      if rejectDuplicateKeys, dict[key] != nil {
        throw MCPJSONParseError.duplicateKey(key)
      }
      skipWhitespace()
      guard peek() == UInt8(ascii: ":") else {
        throw MCPJSONParseError.malformedJSON
      }
      index += 1
      dict[key] = try parseValue(depth: depth)
      skipWhitespace()
      guard let next = peek() else {
        throw MCPJSONParseError.malformedJSON
      }
      index += 1
      if next == UInt8(ascii: "}") {
        return .object(dict)
      }
      if next != UInt8(ascii: ",") {
        throw MCPJSONParseError.malformedJSON
      }
    }
  }

  private mutating func parseArray(depth: Int) throws -> MCPJSONValue {
    guard depth <= Self.maxDepth else {
      throw MCPJSONParseError.maxDepthExceeded
    }
    index += 1
    skipWhitespace()
    if peek() == UInt8(ascii: "]") {
      index += 1
      return .array([])
    }

    var items: [MCPJSONValue] = []
    while true {
      items.append(try parseValue(depth: depth))
      skipWhitespace()
      guard let next = peek() else {
        throw MCPJSONParseError.malformedJSON
      }
      index += 1
      if next == UInt8(ascii: "]") {
        return .array(items)
      }
      if next != UInt8(ascii: ",") {
        throw MCPJSONParseError.malformedJSON
      }
    }
  }
}

extension StrictJSONParser {
  private mutating func parseString() throws -> String {
    guard peek() == UInt8(ascii: "\"") else {
      throw MCPJSONParseError.malformedJSON
    }
    index += 1
    var scalars: [Unicode.Scalar] = []
    var rawSliceStart = index

    func flushRawSlice(upTo end: Int) throws {
      guard end > rawSliceStart else { return }
      guard let chunk = String(bytes: bytes[rawSliceStart..<end], encoding: .utf8) else {
        throw MCPJSONParseError.invalidUTF8
      }
      scalars.append(contentsOf: chunk.unicodeScalars)
    }

    while index < bytes.count {
      let byte = bytes[index]
      if byte == UInt8(ascii: "\"") {
        try flushRawSlice(upTo: index)
        index += 1
        return String(String.UnicodeScalarView(scalars))
      }
      if byte < 0x20 {
        throw MCPJSONParseError.malformedJSON
      }
      if byte == UInt8(ascii: "\\") {
        try flushRawSlice(upTo: index)
        index += 1
        scalars.append(try parseEscapeScalar())
        rawSliceStart = index
        continue
      }
      index += 1
    }
    throw MCPJSONParseError.malformedJSON
  }

  private mutating func parseEscapeScalar() throws -> Unicode.Scalar {
    guard index < bytes.count else {
      throw MCPJSONParseError.malformedJSON
    }
    let esc = bytes[index]
    index += 1
    switch esc {
    case UInt8(ascii: "\""): return Unicode.Scalar(0x22)
    case UInt8(ascii: "\\"): return Unicode.Scalar(0x5C)
    case UInt8(ascii: "/"): return Unicode.Scalar(0x2F)
    case UInt8(ascii: "b"): return Unicode.Scalar(0x08)
    case UInt8(ascii: "f"): return Unicode.Scalar(0x0C)
    case UInt8(ascii: "n"): return Unicode.Scalar(0x0A)
    case UInt8(ascii: "r"): return Unicode.Scalar(0x0D)
    case UInt8(ascii: "t"): return Unicode.Scalar(0x09)
    case UInt8(ascii: "u"):
      let first = try parseHex4()
      if (0xD800...0xDBFF).contains(first) {
        guard index + 2 <= bytes.count,
          bytes[index] == UInt8(ascii: "\\"),
          bytes[index + 1] == UInt8(ascii: "u")
        else {
          throw MCPJSONParseError.malformedJSON
        }
        index += 2
        let second = try parseHex4()
        guard (0xDC00...0xDFFF).contains(second) else {
          throw MCPJSONParseError.malformedJSON
        }
        let codePoint = 0x10000 + ((UInt32(first - 0xD800) << 10) | UInt32(second - 0xDC00))
        guard let scalar = Unicode.Scalar(codePoint) else {
          throw MCPJSONParseError.malformedJSON
        }
        return scalar
      }
      if (0xDC00...0xDFFF).contains(first) {
        throw MCPJSONParseError.malformedJSON
      }
      guard let scalar = Unicode.Scalar(UInt32(first)) else {
        throw MCPJSONParseError.malformedJSON
      }
      return scalar
    default:
      throw MCPJSONParseError.malformedJSON
    }
  }

  private mutating func parseHex4() throws -> UInt16 {
    guard index + 4 <= bytes.count else {
      throw MCPJSONParseError.malformedJSON
    }
    var value: UInt16 = 0
    for _ in 0..<4 {
      let byte = bytes[index]
      index += 1
      let nibble: UInt16
      switch byte {
      case UInt8(ascii: "0")...UInt8(ascii: "9"):
        nibble = UInt16(byte - UInt8(ascii: "0"))
      case UInt8(ascii: "a")...UInt8(ascii: "f"):
        nibble = UInt16(byte - UInt8(ascii: "a") + 10)
      case UInt8(ascii: "A")...UInt8(ascii: "F"):
        nibble = UInt16(byte - UInt8(ascii: "A") + 10)
      default:
        throw MCPJSONParseError.malformedJSON
      }
      value = (value << 4) | nibble
    }
    return value
  }

  private mutating func parseNumber() throws -> MCPJSONValue {
    let start = index
    if peek() == UInt8(ascii: "-") {
      index += 1
    }
    guard let firstDigit = peek() else {
      throw MCPJSONParseError.malformedJSON
    }
    if firstDigit == UInt8(ascii: "0") {
      index += 1
      if let afterZero = peek(), isDigit(afterZero) {
        throw MCPJSONParseError.malformedJSON
      }
    } else if isDigit(firstDigit) {
      while let byte = peek(), isDigit(byte) {
        index += 1
      }
    } else {
      throw MCPJSONParseError.malformedJSON
    }

    var isFloat = false
    if peek() == UInt8(ascii: ".") {
      isFloat = true
      index += 1
      guard let fracFirst = peek(), isDigit(fracFirst) else {
        throw MCPJSONParseError.malformedJSON
      }
      while let byte = peek(), isDigit(byte) {
        index += 1
      }
    }

    if peek() == UInt8(ascii: "e") || peek() == UInt8(ascii: "E") {
      isFloat = true
      index += 1
      if peek() == UInt8(ascii: "+") || peek() == UInt8(ascii: "-") {
        index += 1
      }
      guard let expFirst = peek(), isDigit(expFirst) else {
        throw MCPJSONParseError.malformedJSON
      }
      while let byte = peek(), isDigit(byte) {
        index += 1
      }
    }

    guard let token = String(bytes: bytes[start..<index], encoding: .utf8) else {
      throw MCPJSONParseError.malformedJSON
    }
    if !isFloat, let intValue = Int64(token) {
      return .int(intValue)
    }
    guard let doubleValue = Double(token), doubleValue.isFinite else {
      throw MCPJSONParseError.nonFiniteNumber
    }
    return .double(doubleValue)
  }

  private mutating func expectLiteral(_ literal: [UInt8]) throws {
    guard index + literal.count <= bytes.count else {
      throw MCPJSONParseError.malformedJSON
    }
    for offset in 0..<literal.count where bytes[index + offset] != literal[offset] {
      throw MCPJSONParseError.malformedJSON
    }
    index += literal.count
  }

  private mutating func skipWhitespace() {
    while index < bytes.count {
      switch bytes[index] {
      case 0x20, 0x09, 0x0A, 0x0D:
        index += 1
      default:
        return
      }
    }
  }

  private func peek() -> UInt8? {
    guard index < bytes.count else { return nil }
    return bytes[index]
  }

  private func isDigit(_ byte: UInt8) -> Bool {
    byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
  }
}
