import RelayReadModel
import SwiftUI

/// The editor supplies the last saved, effective grant, never its editable draft.
struct SourceReadinessSelectionCheck: View {
  let source: MCPSource
  let selection: MCPResourceSelection
  let choices: [MCPReaderResource]
  var contactsAllowed = false

  @State private var resourceID: String?
  @State private var kind: SourceSampleKind?
  @State private var request: UUID?
  @State private var result: SourceReadiness?

  private var approved: [MCPReaderResource] {
    choices.filter { selection.resourceIDs.contains($0.id) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Check saved access").font(.headline).accessibilityAddTraits(.isHeader)
      Text("Tests one approved item on this Mac. Nothing is sent to the assistant.")
        .font(.caption).foregroundStyle(.secondary)
      if let resource = approved.first(where: { $0.id == resourceID }) ?? approved.first {
        let options = SourceSampleKind.options(
          for: source, selection: selection, resource: resource, contactsAllowed: contactsAllowed)
        if approved.count > 1 {
          Picker(
            "Approved location",
            selection: Binding(
              get: { resource.id },
              set: {
                resourceID = $0
                kind = nil
                reset()
              })
          ) {
            ForEach(approved) { item in Text(verbatim: item.title).tag(item.id) }
          }
          .accessibilityLabel("Approved location for \(source.displayName)")
        } else {
          Text(verbatim: resource.title).lineLimit(2)
        }
        if let mode = options.first(where: { $0 == kind }) ?? options.first {
          if options.count > 1 {
            Picker(
              "Check",
              selection: Binding(
                get: { mode },
                set: {
                  kind = $0
                  reset()
                })
            ) {
              ForEach(options, id: \.self) { item in Text(item.rawValue).tag(item) }
            }
            .accessibilityLabel("Check type for \(source.displayName)")
          }
          Button("Check \(mode.rawValue)") {
            result = nil
            request = UUID()
          }
          .disabled(request != nil)
          .accessibilityIdentifier("assistant.check.\(source.rawValue)")
          .accessibilityLabel("Check \(source.displayName), \(mode.rawValue)")
          .task(id: request) {
            guard let request else { return }
            defer { if request == self.request { self.request = nil } }
            guard
              let scope = mode.scope(
                source: source, selection: selection, resource: resource,
                contactsAllowed: contactsAllowed)
            else {
              result = SourceReadiness(.configure, "Review this saved selection and try again.")
              return
            }
            guard let reader = LiveScopedReaders.make()[source] else {
              result = .failure(ReaderError.unsupported)
              return
            }
            let check = await SourceReadinessProbe.sample(
              reader: reader, source: source, selection: scope,
              contactsAllowed: contactsAllowed, kind: mode)
            guard !Task.isCancelled, self.request == request else { return }
            result = check
          }
        } else {
          Text("Review this assistant’s saved categories and refresh its choices.")
        }
        if source == .podcasts {
          Text("Playing Next can’t be verified. Check the queue in Podcasts.").font(.caption)
        }
        if source == .callHistory && !contactsAllowed {
          Text("Caller names require separate Contacts access for this assistant.").font(.caption)
        }
      } else {
        Text("No saved location is available. Check setup and refresh the choices.")
      }
      if request != nil {
        ProgressView("Checking…")
      } else if let result {
        SourceReadinessResult(title: source.displayName, result: result)
      }
    }
    .onChange(of: choices) { reset() }
    .onChange(of: selection) { reset() }
    .onChange(of: contactsAllowed) { reset() }
    .onChange(of: source) { reset() }
    .onDisappear { reset() }
  }

  private func reset() {
    request = nil
    result = nil
  }
}

extension SourceReadinessProbe {
  /// Runs only on explicit local request. No cloud call, user query, persistent cursor or copied content.
  static func sample(
    reader: any MCPScopedSourceReading, source: MCPSource, selection: MCPResourceSelection,
    contactsAllowed: Bool = false, kind: SourceSampleKind = .item
  ) async -> SourceReadiness {
    guard source.isExpanded, !selection.resourceIDs.isEmpty else {
      return SourceReadiness(.configure, "Save a selection first.")
    }
    if kind == .voicemail {
      guard source == .callHistory, selection.resourceIDs == ["phone"],
        selection.fields == ["incoming", "voicemail"], selection.canReadContent
      else {
        return SourceReadiness(.configure, "Review saved Phone and voicemail access first.")
      }
    }
    do {
      try Task.checkCancellation()
      let status = await reader.status(for: selection)
      if let problem = SourceReadiness.access(status, source: source) { return problem }
      let request = MCPScopedReadRequest(
        source: source, selection: selection,
        contactsAllowed: false, query: kind == .voicemail ? "voicemail" : nil, limit: 1)
      try request.checkDeadline()
      var page = try await reader.page(request)
      if kind == .voicemail {
        page = try await voicemailSamplePage(reader: reader, request: request, firstPage: page)
      }
      try request.checkDeadline()
      guard let first = page.records.first else {
        if kind == .voicemail {
          return SourceReadiness(
            .empty, "No linked voicemail appeared in recent calls. Check for voicemail in Phone.")
        }
        return SourceReadiness(
          .empty,
          "No eligible item appeared in this sample. Check the saved selection and local sync.")
      }
      guard first.source == source, let resource = first.resourceID,
        selection.resourceIDs.contains(resource)
      else { throw ReaderError.invalid }
      if kind == .caller {
        guard contactsAllowed, source == .callHistory, !selection.canReadContent else {
          throw ReaderError.invalid
        }
        let lookup = MCPScopedReadRequest(
          source: source, selection: selection, contactsAllowed: true, limit: 1,
          deadline: request.deadline)
        let named = try await reader.page(lookup)
        try request.checkDeadline()
        guard named.snapshot == page.snapshot, let match = named.records.first,
          match.source == source, match.resourceID == resource,
          match.rawRecordKey == first.rawRecordKey,
          case .callHistory(_, _, _, _, let masked, _) = first.payload,
          case .callHistory(_, _, _, _, let resolved, _) = match.payload
        else { return SourceReadiness(.busy, "The call changed. Check again.") }
        return resolved != masked && !resolved.isEmpty
          ? SourceReadiness(.ready, "A caller name was resolved for this sample.")
          : SourceReadiness(
            .limited,
            "The call is available. No name was confirmed. Check Contacts access and a matching contact."
          )
      }
      let observed: NormalizedSourceRecord
      if selection.canReadContent {
        guard
          let detail = try await reader.read(rawRecordKey: first.rawRecordKey, request: request),
          detail.source == source, detail.resourceID == resource,
          detail.rawRecordKey == first.rawRecordKey
        else {
          return SourceReadiness(.limited, "Metadata is available. The sample could not be opened.")
        }
        observed = detail
      } else {
        observed = first
      }
      try request.checkDeadline()
      return describe(observed, selection: selection, kind: kind)
    } catch let failure as MCPErrorPayload {
      switch failure.code {
      case .sourceDenied, .consentChanged:
        return SourceReadiness(
          .configure, "Review this assistant’s current access and save its selection again.")
      case .tccRequired: return .failure(ReaderError.denied)
      case .resultTooLarge where source == .books:
        return SourceReadiness(
          .limited,
          "This book has too many highlights or notes to check at once. Try another book or check Book title if enabled."
        )
      case .resultTooLarge where source == .podcasts && selection.fields.contains("saved"):
        return SourceReadiness(
          .limited,
          "Too many saved episodes. Choose fewer shows or turn off Saved and check Playback separately."
        )
      default:
        return SourceReadiness(
          .unavailable, "The sample couldn’t be read. Check setup and try again.")
      }
    } catch {
      return .failure(error)
    }
  }

  // The call reader searches the linked voicemail label in windows of 25 calls.
  // Scan at most four windows within the original deadline and open just one match.
  private static func voicemailSamplePage(
    reader: any MCPScopedSourceReading, request: MCPScopedReadRequest, firstPage: MCPScopedPage
  ) async throws -> MCPScopedPage {
    var page = firstPage
    for _ in 1..<4 {
      guard page.records.isEmpty, let cursor = page.nextCursor else { break }
      try request.checkDeadline()
      let next = MCPScopedReadRequest(
        source: request.source, selection: request.selection, query: request.query,
        cursor: cursor, snapshot: firstPage.snapshot, limit: 1, deadline: request.deadline)
      page = try await reader.page(next)
      guard page.snapshot == firstPage.snapshot else { throw ReaderError.busy }
    }
    return page
  }

  private static func describe(
    _ record: NormalizedSourceRecord, selection: MCPResourceSelection, kind: SourceSampleKind
  ) -> SourceReadiness {
    if case .podcasts(_, _, let position, let saved, _, _) = record.payload {
      if kind == .playback { return content(position != nil, name: "Playback position") }
      if kind == .saved { return content(saved != nil, name: "Saved state") }
    }
    if case .books(_, let type, let highlight, let note, _) = record.payload {
      let expected: [SourceSampleKind: String] = [
        .library: "book", .highlights: "highlight", .notes: "note",
      ]
      if let expected = expected[kind], type != expected { return .failure(ReaderError.invalid) }
      if kind == .library { return SourceReadiness(.ready, "An approved book title was found.") }
      if !selection.canReadContent {
        return SourceReadiness(
          .ready, "Approved annotation metadata is available. Content access is off.")
      }
      if kind == .notes { return content(note?.isEmpty == false, name: "Note text") }
      if kind == .highlights { return content(highlight?.isEmpty == false, name: "Highlight text") }
    }
    if case .safari(let category, _, _, _) = record.payload, !selection.fields.contains(category) {
      return .failure(ReaderError.invalid)
    }
    guard selection.canReadContent else {
      return SourceReadiness(
        .ready, "Eligible metadata is available. This check did not request full content.")
    }
    switch record.payload {
    case .mail(_, _, let text, let available):
      return content(available && text?.isEmpty == false, name: "Message body")
    case .whatsapp(_, _, _, let text):
      return content(text?.isEmpty == false, name: "Message text")
    case .books(_, _, let highlight, let note, _):
      if highlight != nil || note != nil {
        return SourceReadiness(.ready, "The sample includes an approved annotation.")
      }
      return SourceReadiness(
        .limited, "Book metadata is available. No annotation was confirmed for this sample.")
    case .callHistory(_, _, _, _, _, let voicemail) where selection.fields.contains("voicemail"):
      // A pending Whisper job may still have an Apple transcript in the same field.
      let text = voicemail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if text == "Whisper transcription pending" {
        return SourceReadiness(.limited, "Voicemail transcription is pending. Check again later.")
      }
      return content(text.rangeOfCharacter(from: .alphanumerics) != nil, name: "Voicemail text")
    case .podcasts(_, _, _, _, _, let text) where selection.fields.contains("transcripts"):
      return content(text?.isEmpty == false, name: "Cached transcript")
    case .folders(_, let text, _):
      return content(text?.isEmpty == false, name: "Extractable file text")
    default:
      return SourceReadiness(.ready, "An approved item was readable on this Mac.")
    }
  }

  private static func content(_ available: Bool, name: String) -> SourceReadiness {
    available
      ? SourceReadiness(.ready, "\(name) is available for this sample.")
      : SourceReadiness(
        .limited, "Metadata is available. \(name) couldn’t be confirmed for this sample.")
  }
}
