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
  private static let macOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

  private static func supportsPrivateStores(_ major: Int) -> Bool {
    [14, 15, 26, 27].contains(major)
  }

  /// Keep catalog membership and saved permissions independent from build compatibility.
  static func supportedSources(macOSMajor: Int) -> Set<MCPSource> {
    Set(
      MCPSource.allCases.filter { source in
        if !source.isExpanded || source == .folders { return true }
        guard supportsPrivateStores(macOSMajor) else { return false }
        return source != .whatsapp || !WhatsAppReader.productionLayouts.isEmpty
      })
  }

  public static let supportedSources = supportedSources(macOSMajor: macOSMajor)

  /// Local availability, permissions and the exact store still need checks.
  public static func isSupportedInBuild(_ source: MCPSource) -> Bool {
    supportedSources.contains(source)
  }

  public static func make() -> [MCPSource: any MCPScopedSourceReading] {
    #if os(macOS)
      // New OS releases must go through compatibility checks before probing
      // any private application layout. Folder access uses public APIs only.
      guard supportsPrivateStores(macOSMajor)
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
