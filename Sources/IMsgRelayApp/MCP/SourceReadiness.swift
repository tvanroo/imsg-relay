import Foundation
import RelayReadModel

/// Session-only diagnostics. Never keep resource names, sample records or underlying error text.
struct SourceReadiness: Equatable, Sendable {
  enum State: String, Sendable {
    case ready = "Ready"
    case reachable = "Store readable"
    case limited = "Limited"
    case empty = "No sample"
    case permission = "Needs permission"
    case restricted = "Restricted"
    case missing = "Not found"
    case configure = "Setup needed"
    case unavailable = "Unavailable"
    case unsupported = "Unsupported"
    case busy = "Busy"
  }

  let state: State
  let detail: String
  let checkedAt: Date
  var summary: String { state.rawValue }

  init(_ state: State, _ detail: String, checkedAt: Date = Date()) {
    self.state = state
    self.detail = detail
    self.checkedAt = checkedAt
  }

  static func unsupportedInBuild(_ source: MCPSource) -> SourceReadiness? {
    guard !LiveScopedReaders.isSupportedInBuild(source) else { return nil }
    return Self(.unsupported, "\(source.displayName) isn’t available in this version of Mac Relay.")
  }

  /// Finding a container does not establish that a selected item or its content is readable.
  static func resourceList(_ found: Bool, source: MCPSource) -> Self {
    if let problem = unsupportedInBuild(source) { return problem }
    return found ? Self(.reachable, source.setupResourceDescription) : .sample(false, detail: "")
  }

  static func failure(_ error: Error) -> Self {
    switch error as? ReaderError {
    case .unsupported, .invalid:
      return Self(
        .unsupported,
        "Mac Relay can’t safely read this version of the store. Check for an app update.")
    case .denied:
      return Self(.permission, "Access is blocked. Review Privacy & Security and check again.")
    case .unavailable:
      return Self(.missing, "Open the source app and check for a local item. Then try again.")
    case .busy:
      return Self(.busy, "The store is changing. Wait a moment and check again.")
    case .tooLarge:
      return Self(
        .limited, "The local store exceeds the safe check limit. Availability is unknown.")
    case nil:
      return Self(
        .unavailable, "The check couldn’t finish. Confirm the source is available and try again.")
    }
  }

  static func access(_ status: TCCAuthorizationStatus, source: MCPSource) -> Self? {
    if source == .folders {
      switch status {
      case .authorized: return nil
      case .notDetermined: return Self(.configure, "Choose a folder on this Mac first.")
      case .restricted:
        return Self(.restricted, "A folder permission expired. Choose the folder again.")
      case .denied:
        return Self(.permission, "Check the volume is connected, then choose the folder again.")
      }
    }
    if source.isExpanded && status == .restricted {
      if let problem = unsupportedInBuild(source) { return problem }
      return Self(
        .unsupported,
        "Mac Relay couldn’t verify this store. Wait for sync to finish or check for an app update.")
    }
    switch status {
    case .authorized: return nil
    case .restricted:
      return Self(.restricted, "macOS restricts access. Check with the administrator of this Mac.")
    case .denied:
      return Self(.permission, "Review this app’s access in Privacy & Security and try again.")
    case .notDetermined:
      if source == .photos || source == .contacts {
        return Self(.permission, "Choose whether to allow access to this library.")
      }
      return Self(
        .missing,
        "Check for a local item in the source app, then review access in Privacy & Security.")
    }
  }

  static func sample(_ found: Bool, detail: String) -> Self {
    found
      ? Self(.ready, detail)
      : Self(
        .empty,
        "The check ran but found no sample. This can be normal for an empty library. Check a known item on this Mac."
      )
  }
}

extension MCPSource {
  var setupCheckHint: String {
    if let problem = SourceReadiness.unsupportedInBuild(self) { return problem.detail }
    return switch self {
    case .messages: "Verify a recent iMessage and a carrier message separately in Messages."
    case .photos: "A local preview can be available even if the original is in iCloud."
    case .notes: "Check an eligible synced note in Notes."
    case .contacts: "Caller names also require Contacts access for the same assistant."
    case .voiceMemos: "A synced title doesn’t guarantee a local recording or transcript."
    case .immich: "This check requests one item from your configured Immich server."
    case .safari: "Check a bookmark, Reading List item and synced tab separately in Safari."
    case .callHistory: "Check calls first. Voicemail and caller names have separate requirements."
    case .whatsapp: "Verify that WhatsApp Desktop has synced the conversation on this Mac."
    case .mail: "Confirm the message opens in Mail. A subject can sync before its body."
    case .podcasts:
      "Check playback and saved episodes separately. Transcripts need a local copy."
    case .books: "Verify a highlight or note separately from the book title in Books."
    case .folders: "Check a small local file in Finder. Cloud-only files are skipped."
    }
  }

  var setupResourceDescription: String {
    switch self {
    case .safari: "A Safari store is readable. Review each profile and shared category separately."
    case .callHistory: "Call history is readable. Check a known recent call on this Mac."
    case .whatsapp: "An eligible conversation is available on this Mac."
    case .mail:
      "Found a mailbox. Use Check saved access to test a message in an approved mailbox."
    case .podcasts:
      "Found a show. Use Check saved access to test an episode or a local transcript."
    case .books: "Found a book. Use Check saved access to test a highlight or note."
    default: "A local resource is available."
    }
  }
}
