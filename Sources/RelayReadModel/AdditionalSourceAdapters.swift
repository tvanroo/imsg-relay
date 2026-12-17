import AdditionalSourcesCore
import Foundation
import IMsgRelayCore
import RelayCore

// Two eligible rows with the same public identity cannot safely resolve to one detail.
func uniqueRecords(_ records: [NormalizedSourceRecord]) -> [NormalizedSourceRecord] {
  Dictionary(grouping: records, by: \.rawRecordKey).values.compactMap {
    $0.count == 1 ? $0.first : nil
  }
}

// MARK: - Live Contacts Adapter

public enum ContactsProjectionHelper {
  public static func normalize(record: AppleContactRecord) -> NormalizedSourceRecord {
    let assembled = [record.givenName, record.familyName].compactMap(safeName).joined(
      separator: " ")
    let phones = record.phones.prefix(5).compactMap(phone)
    let emails = record.emails.prefix(5).compactMap(email)
    let displayName =
      safeName(record.fullName) ?? assembled.nilIfEmpty
      ?? phones.first ?? emails.first ?? "Unnamed Contact"
    let snippet = [phones.first, emails.first].compactMap { $0 }.joined(separator: " · ")
    return NormalizedSourceRecord(
      source: .contacts, rawRecordKey: record.identifier, timestamp: nil, title: displayName,
      snippet: snippet, hasPreview: false, searchableFields: [displayName] + phones + emails,
      payload: .contact(displayName: displayName, phones: phones, emails: emails),
      truncated: record.phones.count > 5 || record.emails.count > 5)
  }

  private static func safeName(_ value: String?) -> String? {
    guard let value, value.utf8.count <= 512 else { return nil }
    return ImmichAssetPrivacy.text(value)
  }

  private static func phone(_ raw: String) -> String? {
    guard raw.utf8.count <= 64 else { return nil }
    let number = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard number.allSatisfy({ $0.isNumber || " +().-".contains($0) }),
      (7...15).contains(number.filter(\.isNumber).count)
    else { return nil }
    return number
  }

  private static func email(_ raw: String) -> String? {
    guard raw.utf8.count <= 254, let address = ImmichAssetPrivacy.text(raw),
      !address.contains(where: { $0.isWhitespace }),
      !address.contains(where: { "<>?#:".contains($0) }),
      !address.hasPrefix("@"), !address.hasSuffix("@"),
      address.filter({ $0 == "@" }).count == 1
    else { return nil }
    return address
  }
}

public final class ContactsSourceAdapter: ContactsSourceReading, Sendable {
  private let provider: any ContactsReadProviding

  public init(provider: any ContactsReadProviding) {
    self.provider = provider
  }

  public func listContacts() async throws -> [NormalizedSourceRecord] {
    try fetch(ids: nil).sorted(by: NormalizedSourceRecord.newestFirstOrder)
  }

  public func readContact(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
  {
    if case .exact(let id) = keyMatch {
      guard Self.validID(id) else { return nil }
      return try fetch(ids: [id]).first
    }
    let matches = try fetch(ids: nil).filter { keyMatch.matches($0.rawRecordKey) }
    return matches.count == 1 ? matches.first : nil
  }

  func verify(_ records: [NormalizedSourceRecord]) async throws {
    let ids = Set(records.map(\.rawRecordKey))
    guard !ids.isEmpty else { return }
    guard ids.count <= LiveReadModelService.maxLimit, ids.allSatisfy(Self.validID) else {
      throw MCPErrorPayload.itemUnavailable()
    }
    let latest = try fetch(ids: ids)
    guard latest.count == ids.count, records.allSatisfy(latest.contains) else {
      throw MCPErrorPayload.itemUnavailable()
    }
  }

  private static func validID(_ id: String) -> Bool {
    !id.isEmpty && id.utf8.count <= 1024 && !id.contains("\0")
  }

  private func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard provider.authorizationGranted() else { throw MCPErrorPayload.tccRequired() }
    guard ContinuousClock.now < deadline else { throw MCPErrorPayload.serviceUnavailable() }
  }

  private func fetch(ids: Set<String>?) throws -> [NormalizedSourceRecord] {
    let deadline = MCPReadBudget.cutoff
    try check(deadline)
    // One extra row detects an incomplete window or ambiguous identifier.
    let limit = (ids?.count ?? 10_000) + 1
    let rows: [AppleContactRecord]
    do {
      rows = try provider.assistantContacts(identifiers: ids, limit: limit, deadline: deadline)
    } catch {
      try check(deadline)
      throw MCPErrorPayload.serviceUnavailable()
    }
    try check(deadline)
    if let ids {
      guard rows.count < limit,
        rows.allSatisfy({ row in
          ids.contains(where: { $0.utf8.elementsEqual(row.identifier.utf8) })
        })
      else { throw MCPErrorPayload.itemUnavailable() }
    } else if rows.count >= limit {
      throw MCPErrorPayload.resultTooLarge()
    }
    let valid = rows.filter { Self.validID($0.identifier) }
    let groups = Dictionary(grouping: valid, by: \.identifier)
    var results: [NormalizedSourceRecord] = []
    for row in valid where groups[row.identifier]?.count == 1 {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw MCPErrorPayload.serviceUnavailable() }
      results.append(ContactsProjectionHelper.normalize(record: row))
    }
    try check(deadline)
    return results
  }
}

extension String {
  var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}
