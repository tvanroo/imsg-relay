import Foundation
import RelayReadModel

/// The discovery schema and the wire validator must describe exactly the same fields.
/// A nullable value is still a required key. Omitted keys and undeclared fields fail closed.
enum MCPExpandedField {
  case label, optionalLabel, text, date, nonNegative, flag, optionalFlag, url

  static func fields(for source: MCPSource) -> [String: Self]? {
    switch source {
    case .safari:
      return ["kind": .label, "domain": .label, "sanitizedURL": .url, "lastVisitedAt": .date]
    case .callHistory:
      return [
        "service": .label, "direction": .label, "outcome": .label, "durationSeconds": .nonNegative,
        "participant": .label, "voicemailText": .text,
      ]
    case .whatsapp:
      return ["chatKind": .label, "sender": .label, "direction": .label, "text": .text]
    case .mail:
      return ["from": .label, "mailbox": .label, "bodyText": .text, "bodyAvailable": .flag]
    case .podcasts:
      return [
        "show": .label, "lastPlayedAt": .date, "positionSeconds": .nonNegative,
        "saved": .optionalFlag, "queuePosition": .nonNegative, "transcriptText": .text,
      ]
    case .books:
      return [
        "author": .label, "kind": .label, "highlight": .text, "note": .text,
        "chapter": .optionalLabel,
      ]
    case .folders:
      return ["format": .label, "text": .text, "pageRange": .optionalLabel]
    case .photos, .contacts, .messages, .notes, .voiceMemos, .immich:
      return nil
    }
  }

  var schema: MCPJSONValue {
    let base: MCPJSONValue
    switch self {
    case .label, .optionalLabel, .url, .text:
      let maxLength: Int64 = self == .url ? 2048 : (self == .text ? 24576 : 320)
      base = .object([
        "type": .string("string"), "minLength": .int(0), "maxLength": .int(maxLength),
      ])
    case .date:
      base = .object([
        "type": .string("string"), "format": .string("date-time"), "pattern": .string("Z$"),
      ])
    case .nonNegative:
      base = .object([
        "type": .string("integer"), "minimum": .int(0),
        "maximum": .int(MCPToolCatalog.maxIntegerValue),
      ])
    case .flag, .optionalFlag:
      base = .object(["type": .string("boolean")])
    }
    if self == .label || self == .flag { return base }
    return .object(["anyOf": .array([base, .object(["type": .string("null")])])])
  }

  func permits(_ value: MCPJSONValue) -> Bool {
    if value.isNull { return self != .label && self != .flag }
    switch self {
    case .label, .optionalLabel:
      return value.stringValue.map { $0.unicodeScalars.count <= 320 } ?? false
    case .text:
      return value.stringValue.map { $0.utf8.count <= 24576 } ?? false
    case .url:
      guard let raw = value.stringValue, raw.unicodeScalars.count <= 2048,
        let url = URLComponents(string: raw),
        let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
        url.host?.isEmpty == false, url.user == nil, url.password == nil,
        url.query == nil, url.fragment == nil
      else { return false }
      return true
    case .date:
      guard let raw = value.stringValue, raw.hasSuffix("Z") else { return false }
      return MCPDateFormatting.parseISO8601(raw) != nil
    case .nonNegative:
      return value.intValue.map { (0...MCPToolCatalog.maxIntegerValue).contains($0) } ?? false
    case .flag, .optionalFlag:
      return value.boolValue != nil
    }
  }
}
