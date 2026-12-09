import Foundation
import PhoneNumberKit

public final class RelayPhoneNormalizer: @unchecked Sendable {
  private let lock = NSLock()
  private let utility = PhoneNumberUtility()

  public init() {}

  public func normalizeHandle(_ raw: String, defaultRegion: String = "US") -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if trimmed.contains("@") {
      return trimmed.lowercased()
    }
    return normalizePhone(trimmed, defaultRegion: defaultRegion)
  }

  public func normalizePhone(_ raw: String, defaultRegion: String = "US") -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    // Short codes (e.g. 5-6 digits) should remain raw digits so we can detect them reliably.
    let digitsOnly = trimmed.filter(\.isNumber)
    if !trimmed.hasPrefix("+"), digitsOnly.count <= 6, digitsOnly.count >= 3,
      digitsOnly.count == trimmed.filter({ $0.isNumber || $0 == "-" || $0 == " " }).count
    {
      return digitsOnly
    }

    lock.lock()
    defer { lock.unlock() }
    do {
      let parsed = try utility.parse(trimmed, withRegion: defaultRegion, ignoreType: true)
      return utility.format(parsed, toType: .e164)
    } catch {
      return trimmed.lowercased()
    }
  }

  public func isShortCode(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("@"), !trimmed.hasPrefix("+") else { return false }
    let digits = trimmed.filter(\.isNumber)
    let allowed = trimmed.filter { $0.isNumber || $0 == "-" || $0 == " " }
    return allowed.count == trimmed.count && digits.count >= 3 && digits.count <= 6
  }
}
