import CryptoKit
import Foundation
import IMsgCore
import RelayCore

#if os(macOS)
  @preconcurrency import Contacts
  import Photos
#endif

// MARK: - TCC Authorization Checking

public enum TCCAuthorizationStatus: String, Codable, Sendable, Equatable {
  case authorized
  case denied
  case notDetermined = "not_determined"
  case restricted
}

public protocol TCCAuthorizationChecking: Sendable {
  func status(for source: MCPSource) async -> TCCAuthorizationStatus
  func status(for source: MCPSource, selection: MCPResourceSelection) async
    -> TCCAuthorizationStatus
  func requireAccess(for source: MCPSource, selection: MCPResourceSelection) async throws
}

extension TCCAuthorizationChecking {
  public func status(for source: MCPSource, selection: MCPResourceSelection) async
    -> TCCAuthorizationStatus
  {
    await status(for: source)
  }

  public func requireAccess(for source: MCPSource, selection: MCPResourceSelection) async throws {
    guard await status(for: source, selection: selection) == .authorized else {
      throw MCPErrorPayload.tccRequired()
    }
  }
}

public final class StaticTCCAuthorizationChecker: TCCAuthorizationChecking, @unchecked Sendable {
  private let lock = NSLock()
  private var statuses: [MCPSource: TCCAuthorizationStatus]

  public init(
    statuses: [MCPSource: TCCAuthorizationStatus] = Dictionary(
      uniqueKeysWithValues: MCPSource.allCases.map { ($0, .authorized) }
    )
  ) {
    self.statuses = statuses
  }

  public func setStatus(_ status: TCCAuthorizationStatus, for source: MCPSource) {
    lock.withLock { statuses[source] = status }
  }

  public func status(for source: MCPSource) async -> TCCAuthorizationStatus {
    lock.withLock { statuses[source] ?? .denied }
  }
}

public struct LiveTCCAuthorizationChecker: TCCAuthorizationChecking {
  private let scopedReaders: [MCPSource: any MCPScopedSourceReading]
  private let messagesDBPath: String
  private let notesDBPath: String
  private let voiceMemosPath: String

  public init(
    scopedReaders: [MCPSource: any MCPScopedSourceReading] = LiveScopedReaders.make(),
    messagesDBPath: String = MessageStore.defaultPath,
    notesDBPath: String = AdditionalSourcesConfig.defaultNotesDatabasePath,
    voiceMemosPath: String = AdditionalSourcesConfig.defaultVoiceMemosPath
  ) {
    self.scopedReaders = scopedReaders
    self.messagesDBPath = NSString(string: messagesDBPath).expandingTildeInPath
    self.notesDBPath = NSString(string: notesDBPath).expandingTildeInPath
    self.voiceMemosPath = NSString(string: voiceMemosPath).expandingTildeInPath
  }

  public func status(for source: MCPSource) async -> TCCAuthorizationStatus {
    switch source {
    case .messages:
      return Self.fileReadStatus(atPath: messagesDBPath)
    case .notes:
      return Self.fileReadStatus(atPath: notesDBPath)
    case .voiceMemos:
      return Self.fileReadStatus(atPath: voiceMemosPath)
    case .photos:
      #if os(macOS)
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited:
          return .authorized
        case .notDetermined:
          return .notDetermined
        case .restricted:
          return .restricted
        case .denied:
          return .denied
        @unknown default:
          return .denied
        }
      #else
        return .denied
      #endif
    case .contacts:
      #if os(macOS)
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
          return .authorized
        case .notDetermined:
          return .notDetermined
        case .restricted:
          return .restricted
        case .denied:
          return .denied
        @unknown default:
          return .denied
        }
      #else
        return .denied
      #endif
    case .safari, .callHistory, .whatsapp, .mail, .podcasts, .books, .folders:
      return await scopedReaders[source]?.status() ?? .notDetermined
    case .immich:
      if let cfg = try? MultiRelayConfigStore().load(),
        let dest = cfg.assistantImmichDestination,
        DestinationSecretStore().hasSecret(account: dest.keychainAccount)
      {
        return .authorized
      }
      return .notDetermined
    }
  }

  public func status(for source: MCPSource, selection: MCPResourceSelection) async
    -> TCCAuthorizationStatus
  {
    guard source.isExpanded else { return await status(for: source) }
    return await scopedReaders[source]?.status(for: selection) ?? .notDetermined
  }

  public func requireAccess(for source: MCPSource, selection: MCPResourceSelection) async throws {
    let result: TCCAuthorizationStatus
    if source.isExpanded, let reader = scopedReaders[source] as? any SQLiteAccessProbing {
      do {
        result = try await reader.probeAccess(for: selection)
      } catch ReaderError.busy {
        throw MCPErrorPayload.serviceUnavailable()
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw MCPErrorPayload.tccRequired()
      }
    } else {
      result = await status(for: source, selection: selection)
    }
    guard result == .authorized else { throw MCPErrorPayload.tccRequired() }
  }

  private static func fileReadStatus(atPath path: String) -> TCCAuthorizationStatus {
    if FileManager.default.isReadableFile(atPath: path) {
      return .authorized
    }
    if FileManager.default.fileExists(atPath: path) {
      return .denied
    }
    return .notDetermined
  }
}

// MARK: - Normalized Intermediate Record

public struct NormalizedSourceRecord: Sendable, Equatable {
  public enum Payload: Sendable, Equatable, Codable {
    case message(
      direction: MCPMessageDirection,
      service: MCPMessageService,
      participant: String,
      text: String
    )
    case photo(
      mediaType: MCPPhotoMediaType,
      width: Int,
      height: Int,
      albumNames: [String]
    )
    case note(text: String, folder: String)
    case voiceMemo(durationMs: Int, transcript: String?)
    case safari(kind: String, domain: String, sanitizedURL: String?, lastVisitedAt: String?)
    case callHistory(
      service: String, direction: String, outcome: String, durationSeconds: Int?,
      participant: String, voicemailText: String?)
    case whatsapp(chatKind: String, sender: String, direction: String, text: String?)
    case mail(from: String, mailbox: String, bodyText: String?, bodyAvailable: Bool)
    case podcasts(
      show: String, lastPlayedAt: String?, positionSeconds: Int?, saved: Bool?, queuePosition: Int?,
      transcriptText: String?)
    case books(author: String, kind: String, highlight: String?, note: String?, chapter: String?)
    case folders(format: String, text: String?, pageRange: String?)
    case contact(displayName: String, phones: [String], emails: [String])
  }

  public let source: MCPSource
  public let rawRecordKey: String
  public let timestamp: Date?
  public let timestampMicros: Int64?
  public let stableKeyHash: Data
  public let title: String
  public let snippet: String
  public let hasPreview: Bool
  public let searchableFields: [String]
  // Internal snapshot only. Never serialize the library identifier or resource names.
  var photoVersion: PhotoReadVersion?
  var voiceMemoVersion: String?
  var noteVersion: String?
  var messageIdentity: String?
  public let resourceID: String?
  public let truncated: Bool
  public let payload: Payload

  public init(
    source: MCPSource,
    rawRecordKey: String,
    timestamp: Date?,
    title: String,
    snippet: String,
    hasPreview: Bool,
    searchableFields: [String],
    payload: Payload, resourceID: String? = nil, truncated: Bool = false
  ) {
    self.source = source
    self.rawRecordKey = rawRecordKey
    self.timestamp = timestamp
    self.timestampMicros = timestamp.map(MCPTokenCodec.timestampMicros)
    self.stableKeyHash = MCPTokenCodec.keyHash(for: rawRecordKey)
    self.title = title
    self.snippet = snippet
    self.hasPreview = hasPreview
    self.searchableFields = searchableFields
    self.resourceID = resourceID
    self.truncated = truncated
    self.payload = payload
  }

  public func matchesLiteralQuery(_ normalizedQuery: String) -> Bool {
    guard !normalizedQuery.isEmpty else { return false }
    if title.precomposedStringWithCanonicalMapping.range(
      of: normalizedQuery, options: [.caseInsensitive]) != nil
    {
      return true
    }
    if snippet.precomposedStringWithCanonicalMapping.range(
      of: normalizedQuery, options: [.caseInsensitive]) != nil
    {
      return true
    }
    for field in searchableFields {
      if field.precomposedStringWithCanonicalMapping.range(
        of: normalizedQuery, options: [.caseInsensitive]) != nil
      {
        return true
      }
    }
    return false
  }

  public func toSummaryItem(id: String, previewPermitted: Bool) -> MCPSummaryItem {
    MCPSummaryItem(
      source: source,
      id: id,
      when: timestamp.map(MCPDateFormatting.iso8601UTC),
      title: title,
      snippet: snippet,
      hasPreview: hasPreview && previewPermitted
    )
  }

  public func toItemDetail(id: String, previewPermitted: Bool) -> MCPItemDetail {
    let whenString = timestamp.map(MCPDateFormatting.iso8601UTC)
    switch payload {
    case .message(let direction, let service, let participant, let text):
      return .messages(
        MCPMessageDetail(
          id: id,
          when: whenString,
          title: title,
          snippet: snippet,
          direction: direction,
          service: service,
          participant: participant,
          text: text,
          truncated: false
        )
      )
    case .photo(let mediaType, let width, let height, let albumNames):
      let detail = MCPPhotoDetail(
        source: source == .immich ? .immich : .photos,
        id: id,
        when: whenString,
        title: title,
        snippet: snippet,
        hasPreview: hasPreview && previewPermitted,
        mediaType: mediaType,
        width: width,
        height: height,
        albumNames: albumNames,
        truncated: false
      )
      return source == .immich ? .immich(detail) : .photos(detail)
    case .note(let text, let folder):
      return .notes(
        MCPNoteDetail(
          id: id,
          when: whenString,
          title: title,
          snippet: snippet,
          text: text,
          folder: folder,
          truncated: false
        )
      )
    case .voiceMemo(let durationMs, let transcript):
      return .voiceMemos(
        MCPVoiceMemoDetail(
          id: id,
          when: whenString,
          title: title,
          snippet: snippet,
          durationMs: durationMs,
          transcript: transcript,
          truncated: false
        )
      )
    case .safari(let kind, let domain, let sanitizedURL, let lastVisitedAt):
      return .safari(
        MCPSafariDetail(
          id: id, when: whenString, title: title, kind: kind, domain: domain,
          sanitizedURL: sanitizedURL, lastVisitedAt: lastVisitedAt, truncated: truncated))
    case .callHistory(
      let service, let direction, let outcome, let durationSeconds, let participant,
      let voicemailText):
      return .callHistory(
        MCPCallHistoryDetail(
          id: id, when: whenString, title: title, service: service, direction: direction,
          outcome: outcome, durationSeconds: durationSeconds, participant: participant,
          voicemailText: voicemailText, truncated: truncated))
    case .whatsapp(let chatKind, let sender, let direction, let text):
      return .whatsapp(
        MCPWhatsappDetail(
          id: id, when: whenString, title: title, chatKind: chatKind, sender: sender,
          direction: direction, text: text, truncated: truncated))
    case .mail(let from, let mailbox, let bodyText, let bodyAvailable):
      return .mail(
        MCPMailDetail(
          id: id, when: whenString, title: title, from: from, mailbox: mailbox, bodyText: bodyText,
          bodyAvailable: bodyAvailable, truncated: truncated))
    case .podcasts(
      let show, let lastPlayedAt, let positionSeconds, let saved, let queuePosition,
      let transcriptText):
      return .podcasts(
        MCPPodcastsDetail(
          id: id, when: whenString, title: title, show: show, lastPlayedAt: lastPlayedAt,
          positionSeconds: positionSeconds, saved: saved, queuePosition: queuePosition,
          transcriptText: transcriptText, truncated: truncated))
    case .books(let author, let kind, let highlight, let note, let chapter):
      return .books(
        MCPBooksDetail(
          id: id, when: whenString, title: title, author: author, kind: kind, highlight: highlight,
          note: note, chapter: chapter, truncated: truncated))
    case .folders(let format, let text, let pageRange):
      return .folders(
        MCPFoldersDetail(
          id: id, when: whenString, title: title, format: format, text: text, pageRange: pageRange,
          truncated: truncated))
    case .contact(let displayName, let phones, let emails):
      return .contacts(
        MCPContactDetail(
          id: id,
          when: whenString,
          title: title,
          snippet: snippet,
          displayName: displayName,
          phones: phones,
          emails: emails,
          truncated: truncated
        )
      )
    }
  }

  public static func newestFirstOrder(_ lhs: NormalizedSourceRecord, _ rhs: NormalizedSourceRecord)
    -> Bool
  {
    switch (lhs.timestampMicros, rhs.timestampMicros) {
    case (.some(let lts), .some(let rts)):
      if lts != rts { return lts > rts }
      return lhs.stableKeyHash.lexicographicallyPrecedes(rhs.stableKeyHash)
    case (.some, .none):
      return true
    case (.none, .some):
      return false
    case (.none, .none):
      return lhs.stableKeyHash.lexicographicallyPrecedes(rhs.stableKeyHash)
    }
  }
}

// MARK: - Narrow Read-Only Source Protocols

public protocol MessagesSourceReading: Sendable {
  func listEligibleMessages(limitHint: Int) async throws -> [NormalizedSourceRecord]
  func searchEligibleMessages(query: String, limitHint: Int) async throws
    -> [NormalizedSourceRecord]
  func readEligibleMessage(matching keyMatch: MCPRecordKeyMatch) async throws
    -> NormalizedSourceRecord?
}

public protocol PhotosSourceReading: Sendable {
  func listPhotos() async throws -> [NormalizedSourceRecord]
  func searchPhotos(query: String) async throws -> [NormalizedSourceRecord]
  func readPhoto(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
  func loadLocalStillImageData(matching keyMatch: MCPRecordKeyMatch) async throws -> Data
}

extension PhotosSourceReading {
  public func searchPhotos(query: String) async throws -> [NormalizedSourceRecord] {
    try await listPhotos()
  }
}

public protocol NotesSourceReading: Sendable {
  func listNotes() async throws -> [NormalizedSourceRecord]
  func readNote(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
}

public protocol VoiceMemosSourceReading: Sendable {
  func listVoiceMemos() async throws -> [NormalizedSourceRecord]
  func readVoiceMemo(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
}

public protocol ContactsSourceReading: Sendable {
  func listContacts() async throws -> [NormalizedSourceRecord]
  func readContact(matching keyMatch: MCPRecordKeyMatch) async throws -> NormalizedSourceRecord?
}
