import Foundation

public enum ContactSyncAction: Sendable, Equatable, Identifiable {
  case appendToExisting(
    resourceName: String,
    existingName: String,
    addedPhones: [String],
    addedEmails: [String],
    card: ResolvedContactCard
  )
  case createNew(card: ResolvedContactCard, groupName: String)
  case appendToApple(
    contactIdentifier: String,
    existingName: String,
    addedPhones: [String],
    addedEmails: [String]
  )
  case createInApple(displayName: String, phones: [String], emails: [String])
  case cleanupAliases(resourceName: String, existingName: String, removedAliases: [String])
  case skip(handle: String, reason: String)

  public var id: String {
    switch self {
    case .appendToExisting(let res, _, let phones, let emails, _):
      return "append:\(res):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .createNew(let card, _):
      return "create:\(card.normalizedHandle)"
    case .appendToApple(let cid, _, let phones, let emails):
      return "apple-append:\(cid):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .createInApple(let name, let phones, let emails):
      return
        "apple-create:\(name):\(phones.joined(separator: ",")):\(emails.joined(separator: ","))"
    case .cleanupAliases(let res, _, let removed):
      return "cleanup:\(res):\(removed.joined(separator: ","))"
    case .skip(let handle, let reason):
      return "skip:\(handle):\(reason)"
    }
  }

  public var summary: String {
    switch self {
    case .appendToExisting(_, let name, let phones, let emails, _):
      var parts: [String] = []
      if !phones.isEmpty { parts.append("phones: \(phones.joined(separator: ", "))") }
      if !emails.isEmpty { parts.append("emails: \(emails.joined(separator: ", "))") }
      return "Apple → Google: Append to \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .createNew(let card, let group):
      return
        "Apple → Google: Create \"\(card.displayLabel)\" (\(card.normalizedHandle)) in \"\(group)\""
    case .appendToApple(_, let name, let phones, let emails):
      var parts: [String] = []
      if !phones.isEmpty { parts.append("phones: \(phones.joined(separator: ", "))") }
      if !emails.isEmpty { parts.append("emails: \(emails.joined(separator: ", "))") }
      return "Google → Apple: Append to \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .createInApple(let name, let phones, let emails):
      var parts: [String] = []
      if !phones.isEmpty { parts.append(phones.joined(separator: ", ")) }
      if !emails.isEmpty { parts.append(emails.joined(separator: ", ")) }
      return "Google → Apple: Create \"\(name)\" (\(parts.joined(separator: "; ")))"
    case .cleanupAliases(_, let name, let removed):
      return
        "Google Cleanup: Remove placeholder \(removed.joined(separator: ", ")) from \"\(name)\" (real email now exists)"
    case .skip(let handle, let reason):
      return "Skip \(handle) (\(reason))"
    }
  }
}

public struct ContactSyncReport: Sendable, Equatable {
  public let actions: [ContactSyncAction]
  public let appendedCount: Int
  public let createdCount: Int
  public let skippedCount: Int
  public let dryRun: Bool

  public init(actions: [ContactSyncAction], dryRun: Bool) {
    self.actions = actions
    self.dryRun = dryRun
    self.appendedCount =
      actions.filter {
        switch $0 {
        case .appendToExisting, .appendToApple: return true
        default: return false
        }
      }.count
    self.createdCount =
      actions.filter {
        switch $0 {
        case .createNew, .createInApple: return true
        default: return false
        }
      }.count
    self.skippedCount =
      actions.filter {
        if case .skip = $0 { return true }
        return false
      }.count
  }
}
