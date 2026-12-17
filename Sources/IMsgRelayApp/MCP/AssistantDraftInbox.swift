import AppKit
import RelayCore
import RelayMCP
import RelayReadModel
import SwiftUI

/// Only a click in this view can request a handoff. The assistant supplies text,
/// never the action, an account, a recipient, or an attachment.
@MainActor
struct AssistantDraftAccess {
  enum Action { case messages, mail, dismiss }

  let store: AssistantMailStore
  let sender: MCPAssistantIdentity
  let permitted: () -> Bool

  func load() async throws -> [AssistantMailMessage] {
    guard permitted() else { throw AssistantMailError.denied }
    let drafts = try await store.drafts(from: sender)
    guard permitted(), !Task.isCancelled else { throw AssistantMailError.denied }
    return drafts
  }

  func perform(
    _ action: Action, draft: AssistantMailMessage, compose: (Action, String) -> Void
  ) async throws {
    guard permitted(),
      let route = try await store.outgoing(for: sender).first(where: {
        $0.id == draft.routeID && $0.recipient == .draftInbox
      })
    else { throw AssistantMailError.denied }
    try await store.verifyInbox(for: .draftInbox, messages: [draft])
    // The UI can be stale. Check both the exact queued message and the current
    // settings, with no suspension between the final check and opening a composer.
    guard !Task.isCancelled, permitted(), draft.expiresAt > Date() else {
      throw AssistantMailError.denied
    }
    switch action {
    case .dismiss:
      try await store.acknowledge(for: .draftInbox, messageID: draft.id) { $0 == route }
    case .messages, .mail:
      compose(action, draft.text)
    }
  }
}

@MainActor
private final class DraftComposer: NSObject, ObservableObject, NSSharingServiceDelegate {
  @Published var unavailable = false
  private var service: NSSharingService?

  func open(_ action: AssistantDraftAccess.Action, text: String) {
    let name: NSSharingService.Name
    switch action {
    case .messages: name = .composeMessage
    case .mail: name = .composeEmail
    case .dismiss: return
    }
    let items = [text as NSString]
    guard let composer = NSSharingService(named: name), composer.canPerform(withItems: items) else {
      unavailable = true
      return
    }
    unavailable = false
    service = composer
    composer.delegate = self
    composer.recipients = []
    composer.perform(withItems: items)
  }

  func sharingService(
    _ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error
  ) {
    guard service === sharingService else { return }
    service = nil
    unavailable = true
  }

  func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
    if service === sharingService { service = nil }
  }
}

struct AssistantDraftInbox: View {
  @ObservedObject var vm: RelayMCPViewModel
  let sender: MCPAssistantIdentity
  @StateObject private var composer = DraftComposer()
  @State private var draftNotice: String?
  @State private var drafts: [AssistantMailMessage] = []
  @State private var loadedSender: MCPAssistantIdentity?
  @State private var notice: String?
  @State private var action: Task<Void, Never>?
  @State private var refreshID = UUID()

  private var permitted: Bool {
    guard vm.mailReady, !vm.mailBusy, !vm.isTornDown, vm.mailIssue == nil,
      !sender.isRemote || vm.mailCloudOnline
    else { return false }
    return vm.mailSettings.flows.contains {
      $0.enabled && $0.sender == sender && $0.recipient == .draftInbox
        && vm.mailSettings.permitted($0, in: vm.messageConnections)
    }
  }

  private var access: AssistantDraftAccess? {
    guard let store = vm.assistantMail else { return nil }
    return AssistantDraftAccess(store: store, sender: sender) { permitted }
  }

  var body: some View {
    RelayCard(
      title: "Drafts on this Mac",
      subtitle: "Review assistant text carefully. You choose the recipient and press Send.",
      systemImage: "doc.text", tint: .indigo
    ) {
      VStack(alignment: .leading, spacing: 10) {
        if !permitted {
          Text("Drafts are paused until this flow is available.")
        } else if loadedSender == sender {
          if drafts.isEmpty {
            Text("No pending drafts.").foregroundStyle(.secondary)
          } else {
            Text("Drafts stay here until you dismiss them or they expire after 24 hours.")
              .font(.callout).foregroundStyle(.secondary)
            ForEach(drafts) { draft in
              Divider()
              row(draft)
            }
          }
        }
        if let notice {
          Text(notice).foregroundStyle(.secondary)
        }
        if composer.unavailable {
          Text("Couldn’t open the composer. Select the draft text to copy it into a new message.")
            .foregroundStyle(.secondary)
        }
        Button("Refresh drafts") {
          notice = nil
          refreshID = UUID()
        }.disabled(!permitted)
      }
      .disabled(action != nil)
    }
    .task(id: refreshID) {
      while !Task.isCancelled {
        if action == nil { await refresh() }
        do { try await Task.sleep(for: .seconds(10)) } catch { return }
      }
    }
    .onChange(of: sender) { reset() }
    .onChange(of: permitted) { reset() }
    .onDisappear { action?.cancel() }
  }

  private func row(_ draft: AssistantMailMessage) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(verbatim: draft.senderName).fontWeight(.semibold)
        Spacer()
        Text(draft.createdAt, style: .time).foregroundStyle(.secondary)
      }.font(.callout)
      if let draftNotice {
        Label {
          Text(verbatim: draftNotice).fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "info.circle")
        }
        .font(.callout).foregroundStyle(.secondary)
      }
      Text(verbatim: draft.text)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
      HStack {
        Button("Open in Messages") { run(.messages, draft) }
        Button("Open in Mail") { run(.mail, draft) }
        Spacer()
        Button("Dismiss draft") { run(.dismiss, draft) }
      }
    }
  }

  private func reset() {
    action?.cancel()
    drafts = []
    loadedSender = nil
    notice = nil
    composer.unavailable = false
    refreshID = UUID()
  }

  // The notice is only for the person reviewing a draft on this Mac.
  // Keep it outside the selectable copy and the handoff to either composer.
  static var reviewNotice: String? { SourceNotice.text(for: "assistant_notes") }

  private func refresh() async {
    guard permitted, let access else { return }
    do {
      let pending = try await access.load()
      guard !Task.isCancelled else { return }
      draftNotice = Self.reviewNotice
      loadedSender = sender
      drafts = pending
    } catch {
      guard !Task.isCancelled else { return }
      drafts = []
      loadedSender = nil
      notice = "Drafts aren’t available right now. Try refreshing."
    }
  }

  private func run(_ choice: AssistantDraftAccess.Action, _ draft: AssistantMailMessage) {
    guard action == nil, let access else { return }
    notice = nil
    composer.unavailable = false
    action = Task { @MainActor in
      defer { action = nil }
      do {
        try await access.perform(choice, draft: draft, compose: composer.open)
      } catch {
        guard !Task.isCancelled else { return }
        notice = "This draft is no longer available. Check that the flow is on."
      }
      refreshID = UUID()
    }
  }
}
