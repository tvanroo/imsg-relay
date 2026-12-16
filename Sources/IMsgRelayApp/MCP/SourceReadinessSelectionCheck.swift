import RelayReadModel
import SwiftUI

/// The editor supplies the last saved, effective grant, never its editable draft.
struct SourceReadinessSelectionCheck: View {
  let source: MCPSource
  let selection: MCPResourceSelection
  var contactsAllowed = false

  @State private var request: UUID?
  @State private var result: SourceReadiness?

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Button(selection.canReadContent ? "Check One Approved Item" : "Check Approved Metadata") {
        result = nil
        request = UUID()
      }
      .disabled(request != nil || selection.resourceIDs.isEmpty)
      .accessibilityIdentifier("assistant.check.\(source.rawValue)")
      Text("Tests the saved selection on this Mac. Nothing is sent to the assistant.")
        .font(.caption)
        .foregroundStyle(.secondary)
      if request != nil {
        ProgressView("Checking…")
      } else if let result {
        SourceReadinessResult(title: source.displayName, result: result)
      }
    }
    .task(id: request) {
      guard let request else { return }
      guard let reader = LiveScopedReaders.make()[source] else {
        result = .failure(ReaderError.unsupported)
        self.request = nil
        return
      }
      let check = await SourceReadinessProbe.sample(
        reader: reader, source: source, selection: selection, contactsAllowed: contactsAllowed)
      guard !Task.isCancelled, self.request == request else { return }
      self.request = nil
      result = check
    }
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
  /// Runs only on explicit local request. No cloud call, search text, persistent cursor or copied content.
  static func sample(
    reader: any MCPScopedSourceReading, source: MCPSource, selection: MCPResourceSelection,
    contactsAllowed: Bool = false
  ) async -> SourceReadiness {
    guard source.isExpanded, !selection.resourceIDs.isEmpty else {
      return SourceReadiness(.configure, "Save a selection first.")
    }
    do {
      try Task.checkCancellation()
      let status = await reader.status(for: selection)
      if let problem = SourceReadiness.access(status, source: source) { return problem }
      let request = MCPScopedReadRequest(
        source: source, selection: selection,
        contactsAllowed: source == .callHistory && contactsAllowed, limit: 1)
      try request.checkDeadline()
      let page = try await reader.page(request)
      try request.checkDeadline()
      guard let first = page.records.first else {
        return SourceReadiness(
          .empty,
          "No eligible item appeared in this sample. Check the saved selection and local sync.")
      }
      guard first.source == source, let resource = first.resourceID,
        selection.resourceIDs.contains(resource)
      else { throw ReaderError.invalid }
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
      return describe(observed, selection: selection)
    } catch let failure as MCPErrorPayload {
      switch failure.code {
      case .sourceDenied, .consentChanged:
        return SourceReadiness(
          .configure, "Review this assistant’s current access and save its selection again.")
      case .tccRequired: return .failure(ReaderError.denied)
      default:
        return SourceReadiness(
          .unavailable, "The sample couldn’t be read. Check setup and try again.")
      }
    } catch {
      return .failure(error)
    }
  }

  private static func describe(
    _ record: NormalizedSourceRecord, selection: MCPResourceSelection
  ) -> SourceReadiness {
    guard selection.canReadContent else {
      return SourceReadiness(.ready, "Eligible metadata is available. Content access is off.")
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
      return content(voicemail?.isEmpty == false, name: "Voicemail text")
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
