import Foundation

// Bound the doubly encoded MCP result (structured content plus its escaped JSON text).
// Split on grapheme boundaries, including for strings with many quotes and backslashes.
private struct DetailBudget {
  var remaining = 24 * 1024
  var wireRemaining = 112 * 1024
  var truncated: Bool

  mutating func clip(_ value: String?, max: Int = 24 * 1024) -> String? {
    guard let value else { return nil }
    var prefix = ""
    for character in value.prefix(max) {
      let size = character.utf8.count
      guard size <= remaining else { break }
      let cost = character.utf8.reduce(0) { total, byte in
        switch byte {
        case 0..<32: total + 13
        case 34, 47, 92: total + 6
        default: total + 2
        }
      }
      guard cost <= wireRemaining else { break }
      prefix.append(character)
      remaining -= size
      wireRemaining -= cost
    }
    truncated = truncated || prefix.utf8.count != value.utf8.count
    return prefix
  }
}

public struct MCPSafariDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let kind: String
  public let domain: String
  public let sanitizedURL: String?
  public let lastVisitedAt: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, kind: String, domain: String, sanitizedURL: String?,
    lastVisitedAt: String?, truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .safari
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.kind = budget.clip(kind, max: 320) ?? ""
    self.domain = budget.clip(domain, max: 320) ?? ""
    self.sanitizedURL = sanitizedURL.flatMap { $0.utf8.count <= 2048 ? $0 : nil }
    self.lastVisitedAt = budget.clip(lastVisitedAt, max: 320)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(kind, forKey: .kind)
    try c.encode(domain, forKey: .domain)
    try c.encode(sanitizedURL, forKey: .sanitizedURL)
    try c.encode(lastVisitedAt, forKey: .lastVisitedAt)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPCallHistoryDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let service: String
  public let direction: String
  public let outcome: String
  public let durationSeconds: Int?
  public let participant: String
  public let voicemailText: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, service: String, direction: String, outcome: String,
    durationSeconds: Int?, participant: String, voicemailText: String?, truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .callHistory
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.service = budget.clip(service, max: 320) ?? ""
    self.direction = budget.clip(direction, max: 320) ?? ""
    self.outcome = budget.clip(outcome, max: 320) ?? ""
    self.durationSeconds = durationSeconds
    self.participant = budget.clip(participant, max: 320) ?? ""
    self.voicemailText = budget.clip(voicemailText)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(service, forKey: .service)
    try c.encode(direction, forKey: .direction)
    try c.encode(outcome, forKey: .outcome)
    try c.encode(durationSeconds, forKey: .durationSeconds)
    try c.encode(participant, forKey: .participant)
    try c.encode(voicemailText, forKey: .voicemailText)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPWhatsappDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let chatKind: String
  public let sender: String
  public let direction: String
  public let text: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, chatKind: String, sender: String, direction: String,
    text: String?, truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .whatsapp
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.chatKind = budget.clip(chatKind, max: 320) ?? ""
    self.sender = budget.clip(sender, max: 320) ?? ""
    self.direction = budget.clip(direction, max: 320) ?? ""
    self.text = budget.clip(text)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(chatKind, forKey: .chatKind)
    try c.encode(sender, forKey: .sender)
    try c.encode(direction, forKey: .direction)
    try c.encode(text, forKey: .text)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPMailDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let from: String
  public let mailbox: String
  public let bodyText: String?
  public let bodyAvailable: Bool
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, from: String, mailbox: String, bodyText: String?,
    bodyAvailable: Bool, truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .mail
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.from = budget.clip(from, max: 320) ?? ""
    self.mailbox = budget.clip(mailbox, max: 320) ?? ""
    self.bodyText = budget.clip(bodyText)
    self.bodyAvailable = bodyAvailable
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(from, forKey: .from)
    try c.encode(mailbox, forKey: .mailbox)
    try c.encode(bodyText, forKey: .bodyText)
    try c.encode(bodyAvailable, forKey: .bodyAvailable)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPPodcastsDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let show: String
  public let lastPlayedAt: String?
  public let positionSeconds: Int?
  public let saved: Bool?
  public let queuePosition: Int?
  public let transcriptText: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, show: String, lastPlayedAt: String?,
    positionSeconds: Int?, saved: Bool?, queuePosition: Int?, transcriptText: String?,
    truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .podcasts
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.show = budget.clip(show, max: 320) ?? ""
    self.lastPlayedAt = budget.clip(lastPlayedAt, max: 320)
    self.positionSeconds = positionSeconds
    self.saved = saved
    self.queuePosition = queuePosition
    self.transcriptText = budget.clip(transcriptText)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(show, forKey: .show)
    try c.encode(lastPlayedAt, forKey: .lastPlayedAt)
    try c.encode(positionSeconds, forKey: .positionSeconds)
    try c.encode(saved, forKey: .saved)
    try c.encode(queuePosition, forKey: .queuePosition)
    try c.encode(transcriptText, forKey: .transcriptText)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPBooksDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let author: String
  public let kind: String
  public let highlight: String?
  public let note: String?
  public let chapter: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, author: String, kind: String, highlight: String?,
    note: String?, chapter: String?, truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .books
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.author = budget.clip(author, max: 320) ?? ""
    self.kind = budget.clip(kind, max: 320) ?? ""
    self.highlight = budget.clip(highlight)
    self.note = budget.clip(note)
    self.chapter = budget.clip(chapter, max: 320)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(author, forKey: .author)
    try c.encode(kind, forKey: .kind)
    try c.encode(highlight, forKey: .highlight)
    try c.encode(note, forKey: .note)
    try c.encode(chapter, forKey: .chapter)
    try c.encode(truncated, forKey: .truncated)
  }
}

public struct MCPFoldersDetail: Codable, Sendable, Equatable {
  public let source: MCPSource
  public let id: String
  public let when: String?
  public let title: String
  public let format: String
  public let text: String?
  public let pageRange: String?
  public let truncated: Bool

  public init(
    id: String, when: String?, title: String, format: String, text: String?, pageRange: String?,
    truncated: Bool = false
  ) {
    var budget = DetailBudget(truncated: truncated)
    self.source = .folders
    self.id = id
    self.when = when
    self.title = budget.clip(title, max: 160) ?? ""
    self.format = budget.clip(format, max: 320) ?? ""
    self.text = budget.clip(text)
    self.pageRange = budget.clip(pageRange, max: 320)
    self.truncated = budget.truncated
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(source, forKey: .source)
    try c.encode(id, forKey: .id)
    try c.encode(when, forKey: .when)
    try c.encode(title, forKey: .title)
    try c.encode(format, forKey: .format)
    try c.encode(text, forKey: .text)
    try c.encode(pageRange, forKey: .pageRange)
    try c.encode(truncated, forKey: .truncated)
  }
}
