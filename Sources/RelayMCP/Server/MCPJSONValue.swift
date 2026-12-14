import Foundation

public enum MCPJSONParseError: Error, Equatable, Sendable {
  case invalidUTF8
  case malformedJSON
  case duplicateKey(String)
  case nonFiniteNumber
  case maxDepthExceeded
}

public enum MCPJSONValue: Sendable, Equatable, Codable {
  case object([String: MCPJSONValue])
  case array([MCPJSONValue])
  case string(String)
  case int(Int64)
  case double(Double)
  case bool(Bool)
  case null

  public static func integer(_ value: Int) -> MCPJSONValue {
    .int(Int64(value))
  }

  public var objectValue: [String: MCPJSONValue]? {
    guard case .object(let dict) = self else { return nil }
    return dict
  }

  public var arrayValue: [MCPJSONValue]? {
    guard case .array(let array) = self else { return nil }
    return array
  }

  public var stringValue: String? {
    guard case .string(let value) = self else { return nil }
    return value
  }

  public var intValue: Int64? {
    guard case .int(let value) = self else { return nil }
    return value
  }

  public var doubleValue: Double? {
    switch self {
    case .double(let value):
      return value
    case .int(let value):
      return Double(value)
    default:
      return nil
    }
  }

  public var boolValue: Bool? {
    guard case .bool(let value) = self else { return nil }
    return value
  }

  public var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  public subscript(key: String) -> MCPJSONValue? {
    guard case .object(let dict) = self else { return nil }
    return dict[key]
  }

  // MARK: - Codable

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
      return
    }
    if let boolValue = try? container.decode(Bool.self) {
      self = .bool(boolValue)
      return
    }
    if let intValue = try? container.decode(Int64.self) {
      self = .int(intValue)
      return
    }
    if let doubleValue = try? container.decode(Double.self) {
      guard doubleValue.isFinite else {
        throw DecodingError.dataCorruptedError(
          in: container,
          debugDescription: "Non-finite JSON number"
        )
      }
      self = .double(doubleValue)
      return
    }
    if let stringValue = try? container.decode(String.self) {
      self = .string(stringValue)
      return
    }
    if let arrayValue = try? container.decode([MCPJSONValue].self) {
      self = .array(arrayValue)
      return
    }
    if let objectValue = try? container.decode([String: MCPJSONValue].self) {
      self = .object(objectValue)
      return
    }
    throw DecodingError.dataCorruptedError(
      in: container,
      debugDescription: "Unsupported JSON value"
    )
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .bool(let value):
      try container.encode(value)
    case .int(let value):
      try container.encode(value)
    case .double(let value):
      guard value.isFinite else {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: encoder.codingPath,
            debugDescription: "Non-finite JSON number"
          )
        )
      }
      try container.encode(value)
    case .string(let value):
      try container.encode(value)
    case .array(let value):
      try container.encode(value)
    case .object(let value):
      try container.encode(value)
    }
  }

  // MARK: - Deterministic Serialization & Parsing

  public static var compactEncoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  public func serializedData() throws -> Data {
    try Self.compactEncoder.encode(self)
  }

  public func serializedString() throws -> String {
    let data = try serializedData()
    guard let text = String(data: data, encoding: .utf8) else {
      throw MCPJSONParseError.invalidUTF8
    }
    return text
  }

  public func serializedByteCount() throws -> Int {
    try serializedData().count
  }

  public static func fromEncodable<T: Encodable>(
    _ value: T,
    encoder: JSONEncoder = MCPJSONValue.compactEncoder
  ) throws -> MCPJSONValue {
    let data = try encoder.encode(value)
    return try parse(data, rejectDuplicateKeys: true)
  }

  public static func parse(_ data: Data, rejectDuplicateKeys: Bool = true) throws -> MCPJSONValue {
    guard String(data: data, encoding: .utf8) != nil else {
      throw MCPJSONParseError.invalidUTF8
    }
    var parser = StrictJSONParser(bytes: Array(data), rejectDuplicateKeys: rejectDuplicateKeys)
    return try parser.parseRoot()
  }

  public static func parse(_ string: String, rejectDuplicateKeys: Bool = true) throws
    -> MCPJSONValue
  {
    try parse(Data(string.utf8), rejectDuplicateKeys: rejectDuplicateKeys)
  }
}
