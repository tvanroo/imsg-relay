import Foundation

public enum CrockfordLicenseCodeError: Error, Equatable, Sendable, LocalizedError {
  case invalidLength(Int)
  case invalidCharacter(Character)

  public var errorDescription: String? {
    switch self {
    case .invalidLength(let count):
      return "License code must contain 16 Crockford symbols (got \(count))."
    case .invalidCharacter(let character):
      return "License code contains unsupported symbol '\(character)'."
    }
  }
}

/// Validated, normalized Mac Relay durable license code (`MRLY-XXXX-XXXX-XXXX-XXXX`).
/// Plaintext is redacted in `description` and `debugDescription`.
public struct CrockfordLicenseCode: Equatable, Hashable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public static let prefix = "MRLY"
  public static let symbolCount = 16
  public static let alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  private static let alphabetSet = Set(alphabet)

  /// Normalized 16-character Crockford Base32 payload without prefix or separators.
  public let normalizedSymbols: String

  /// Canonical hyphenated form `MRLY-XXXX-XXXX-XXXX-XXXX`.
  public var canonical: String {
    let groups = Self.splitIntoGroupsOfFour(normalizedSymbols)
    return "\(Self.prefix)-\(groups.joined(separator: "-"))"
  }

  /// Redacted display representation `MRLY-••••-••••-••••-<last4>`.
  public var masked: String {
    let suffix = normalizedSymbols.suffix(4)
    return "\(Self.prefix)-••••-••••-••••-\(suffix)"
  }

  public var description: String { masked }
  public var debugDescription: String { masked }

  public init(parsing raw: String) throws(CrockfordLicenseCodeError) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let uppercased = trimmed.uppercased()
    let noHyphens = uppercased.replacingOccurrences(of: "-", with: "")

    let body: String
    if uppercased.hasPrefix("\(Self.prefix)-") {
      body = String(noHyphens.dropFirst(Self.prefix.count))
    } else if noHyphens.count == Self.prefix.count + Self.symbolCount
      && noHyphens.hasPrefix(Self.prefix)
    {
      body = String(noHyphens.dropFirst(Self.prefix.count))
    } else {
      body = noHyphens
    }

    guard body.count == Self.symbolCount else {
      throw .invalidLength(body.count)
    }

    var normalized = ""
    normalized.reserveCapacity(Self.symbolCount)
    for character in body {
      let mapped: Character
      switch character {
      case "O":
        mapped = "0"
      case "I", "L":
        mapped = "1"
      default:
        mapped = character
      }
      guard Self.alphabetSet.contains(mapped) else {
        throw .invalidCharacter(character)
      }
      normalized.append(mapped)
    }

    self.normalizedSymbols = normalized
  }

  /// Validates whether a string already matches canonical `MRLY-XXXX-XXXX-XXXX-XXXX` without alias normalization.
  public static func isCanonical(_ value: String) -> Bool {
    guard value.count == 24, value.hasPrefix("\(prefix)-") else {
      return false
    }
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5, parts[0] == prefix else {
      return false
    }
    return parts.dropFirst().allSatisfy { group in
      group.count == 4 && group.allSatisfy { alphabetSet.contains($0) }
    }
  }

  private static func splitIntoGroupsOfFour(_ symbols: String) -> [Substring] {
    var groups: [Substring] = []
    groups.reserveCapacity(4)
    var index = symbols.startIndex
    while index < symbols.endIndex {
      let next = symbols.index(index, offsetBy: 4, limitedBy: symbols.endIndex) ?? symbols.endIndex
      groups.append(symbols[index..<next])
      index = next
    }
    return groups
  }
}
