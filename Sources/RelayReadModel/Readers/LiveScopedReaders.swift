import Foundation

/// Local settings only. Never send resource labels or identities to an assistant.
public struct MCPReaderResource: Identifiable, Equatable, Sendable {
  public let id: String
  public let title: String
  public let requiredField: String?

  public init(id: String, title: String, requiredField: String? = nil) {
    self.id = id
    self.title = title
    self.requiredField = requiredField
  }
}

public enum ReaderError: Error, Sendable, Equatable {
  case unsupported
  case unavailable
  case busy
  case denied
  case invalid
  case tooLarge
}

public enum LiveScopedReaders {
  public static func make() -> [MCPSource: any MCPScopedSourceReading] {
    #if os(macOS)
      // New OS releases must go through compatibility checks before probing
      // any private application layout. Folder access uses public APIs only.
      guard [14, 15, 26, 27].contains(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
      else { return [.folders: FoldersReader()] }
      return [
        .safari: SafariReader(),
        .callHistory: CallHistoryReader(),
        .whatsapp: WhatsAppReader(),
        .mail: MailReader(),
        .podcasts: PodcastsReader(),
        .books: BooksReader(),
        .folders: FoldersReader(),
      ]
    #else
      [:]
    #endif
  }

  /// All selections start empty. A content grant is still necessary to read any body.
  public static func fields(for source: MCPSource) -> [String] {
    switch source {
    case .safari: ["history", "tabs", "reading_list", "bookmarks"]
    case .callHistory: ["incoming", "outgoing", "voicemail"]
    case .podcasts: ["playback", "saved", "queue", "transcripts"]
    case .books: ["library", "highlights", "notes"]
    default: []
    }
  }
}
