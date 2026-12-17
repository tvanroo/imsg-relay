import RelayReadModel
import SwiftUI

extension MCPSource {
  var displayName: String {
    switch self {
    case .messages: return "Messages"
    case .photos: return "Photos"
    case .notes: return "Notes"
    case .voiceMemos: return "Voice Memos"
    case .contacts: return "Contacts"
    case .immich: return "Immich"
    case .safari: return "Safari"
    case .callHistory: return "Call History"
    case .whatsapp: return "WhatsApp"
    case .mail: return "Mail"
    case .podcasts: return "Podcasts"
    case .books: return "Books"
    case .folders: return "Folders and vaults"
    }
  }

  var descriptionText: String {
    if let problem = SourceReadiness.unsupportedInBuild(self) { return problem.detail }
    switch self {
    case .messages: return "Read conversations available in Messages on this Mac"
    case .photos:
      return
        "Photo details can include location and recognized text. Image previews need permission."
    case .notes: return "Unlocked Apple Notes and their folders"
    case .voiceMemos: return "Voice Memos metadata and available transcripts"
    case .contacts: return "Apple Contacts names, handles, and email addresses"
    case .immich:
      return
        "Search your Immich library. Results can include location. Image previews need permission."
    case .safari:
      return
        "Selected profiles and browsing categories. Full content adds sanitized destination paths."
    case .callHistory:
      return
        "Selected calls with masked numbers. Full content adds caller details and optional voicemail text. Caller names also need Contacts."
    case .whatsapp:
      return "Eligible desktop chats and participants. Full content adds available message text."
    case .mail:
      return
        "Senders, subjects and dates in chosen mailboxes. Full content adds downloaded message text."
    case .podcasts:
      return
        "Episodes and selected listening activity. Full content can include cached transcripts."
    case .books:
      return
        "Selected titles, authors and annotation types. Full content adds chosen highlights and notes."
    case .folders:
      return
        "File names, types and dates in chosen folders. Full content adds eligible local PDF, Markdown and plain text."
    }
  }

  var systemImage: String {
    switch self {
    case .messages: return "bubble.left.and.bubble.right"
    case .photos: return "photo.on.rectangle"
    case .notes: return "note.text"
    case .voiceMemos: return "waveform"
    case .contacts: return "person.crop.circle"
    case .immich: return "photo.stack"
    case .safari: return "safari"
    case .callHistory: return "phone"
    case .whatsapp: return "message"
    case .mail: return "envelope"
    case .podcasts: return "dot.radiowaves.left.and.right"
    case .books: return "book"
    case .folders: return "folder"
    }
  }

  var tintColor: Color {
    switch self {
    case .messages: return .blue
    case .photos: return .pink
    case .notes: return .orange
    case .voiceMemos: return .red
    case .contacts: return .green
    case .immich: return .indigo
    case .safari: return .blue
    case .callHistory: return .green
    case .whatsapp: return .green
    case .mail: return .blue
    case .podcasts: return .purple
    case .books: return .orange
    case .folders: return .teal
    }
  }

  var permissionRequirementLabel: String {
    guard LiveScopedReaders.isSupportedInBuild(self) else { return "Unavailable in this version" }
    switch self {
    case .folders: return "Folder selection"
    case .messages, .notes, .voiceMemos, .safari, .callHistory, .mail, .books, .podcasts, .whatsapp:
      return "Full Disk Access"
    case .photos:
      return "Photos Access"
    case .contacts:
      return "Contacts Access"
    case .immich:
      return "Immich API Destination"
    }
  }
}

extension TCCAuthorizationStatus {
  var displayName: String {
    switch self {
    case .authorized: return "Authorized"
    case .denied: return "Denied"
    case .notDetermined: return "Not Determined"
    case .restricted: return "Restricted"
    }
  }

  var tintColor: Color {
    switch self {
    case .authorized: return .green
    case .denied, .restricted: return .red
    case .notDetermined: return .orange
    }
  }
}
