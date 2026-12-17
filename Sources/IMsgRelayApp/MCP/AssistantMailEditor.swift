import RelayMCP
import RelayReadModel
import SwiftUI

extension RelayMCPViewModel {
  func assistantMailRows() -> [HubRow] {
    let endpoints = messageConnections
    return mailSettings.flows.map { flow in
      let from = endpoints.first { $0.id == flow.sender }
      let to = endpoints.first { $0.id == flow.recipient }
      let remote = [from, to].contains { $0?.hubID.hasPrefix("cloud/") == true }
      let available =
        mailSettings.permitted(flow, in: endpoints)
        && (!remote || mailCloudOnline) && mailIssue == nil && assistantMail != nil
      let state = !flow.enabled ? "Off" : mailBusy ? "Updating" : available ? "On" : "Paused"
      return HubRow(
        id: "assistant-mail/" + flow.id.uuidString, scope: .assistants,
        icon: "paperplane", tint: .indigo, title: from?.name ?? "Unavailable sender",
        detail: "Assistant messages · One way · Up to 24 hours on this Mac",
        status: state, target: EditorTarget(.assistantMail, flow.id.uuidString),
        destination: to?.name ?? "Unavailable recipient")
    }
  }
}

struct AssistantMailEditor: View {
  @ObservedObject var vm: RelayMCPViewModel
  let open: (EditorTarget) -> Void
  @State private var original: AssistantMailSettings
  @State private var connectionID: MCPAssistantIdentity?
  @State private var editing: MessageDirection?
  private let target: String?
  @State private var draft: AssistantMailSettings
  @State private var from: MCPAssistantIdentity?
  @State private var to: MCPAssistantIdentity?
  @State private var enabled: Bool
  @State private var removing = false
  @State private var saving = false
  @State private var failed = false
  @Environment(\.dismiss) private var dismiss

  init(vm: RelayMCPViewModel, target: String?, open: @escaping (EditorTarget) -> Void) {
    self.vm = vm
    self.target = target
    self.open = open
    let route = vm.mailSettings.flows.first { $0.id.uuidString == target }
    _editing = State(initialValue: route)
    _connectionID = State(initialValue: vm.messageConnections.first { $0.hubID == target }?.id)
    _original = State(initialValue: vm.mailSettings)
    _draft = State(initialValue: vm.mailSettings)
    _from = State(initialValue: route?.sender)
    _to = State(initialValue: route?.recipient)
    _enabled = State(initialValue: route?.enabled ?? false)
  }

  private var endpoints: [MessageConnection] { vm.messageConnections }
  private var sender: MessageConnection? { endpoints.first { $0.id == from } }
  private var recipient: MessageConnection? { endpoints.first { $0.id == to } }
  private var limit: MessageConnection? { endpoints.first { $0.id == connectionID } }
  private var flow: MessageDirection? {
    guard let from, let to, from != to else { return nil }
    return MessageDirection(
      id: editing?.id ?? UUID(), sender: from, recipient: to, enabled: enabled)
  }

  private var duplicate: Bool {
    draft.flows.contains { $0.id != editing?.id && $0.sender == from && $0.recipient == to }
  }

  private var atCapacity: Bool {
    editing == nil && draft.flows.count >= AssistantMailStore.maximumRoutes
  }

  private var canSave: Bool {
    guard !vm.mailBusy, vm.assistantMail != nil, original == vm.mailSettings else { return false }
    if limit != nil { return original != draft || vm.mailIssue != nil }
    if atCapacity { return false }
    guard target == nil || editing != nil, let flow, !duplicate else { return false }
    if !enabled && editing?.sender == from && editing?.recipient == to { return true }
    guard sender?.supportsSend == true, recipient?.supportsReceive == true else { return false }
    return !enabled || draft.permitted(flow, in: endpoints)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayPageHeader(
        title: limit?.name ?? "Assistant messages",
        subtitle: "Exchange short notes through this Mac. Each direction needs your permission."
      ) {
        Button("Cancel") { dismiss() }
        Button("Save") { save() }
          .buttonStyle(.borderedProminent).disabled(!canSave)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let issue = vm.mailIssue {
            Label(issue, systemImage: "exclamationmark.triangle")
            Button("Try again") { vm.reconcileAssistantMail() }
          }
          if vm.assistantMail == nil {
            Text(
              "Messaging is unavailable. Check that Mac Relay can save files in Application Support."
            )
          } else if failed || original != vm.mailSettings && !saving {
            Text("Your settings changed. Return to the previous screen and review them again.")
          } else if let limit {
            connectionLimits(limit)
          } else if editing != nil || target == nil {
            directionEditor
          } else {
            Text("This connection is no longer available.")
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .disabled(saving)
    .padding(22)
    .frame(maxWidth: 850, maxHeight: .infinity, alignment: .topLeading)
    .confirmationDialog(
      "Delete this direction and its queued messages?", isPresented: $removing
    ) {
      Button("Delete flow", role: .destructive) { save(remove: true) }
    }
  }

  private func connectionLimits(_ item: MessageConnection) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      RelayCard(
        title: "Assistant messages",
        subtitle: "Turning a permission off stops its flows and clears queued notes.",
        systemImage: "paperplane", tint: .indigo
      ) {
        permission(item, sends: true)
        permission(item, sends: false)
        Text("Turning a permission on leaves stopped flows off. Use Flows to enable a direction.")
          .font(.callout).foregroundStyle(.secondary)
      }
      if draft == original {
        ForEach(original.flows.filter { $0.sender == item.id || $0.recipient == item.id }) {
          route in
          if let row = vm.assistantMailRows().first(where: { $0.target.id == route.id.uuidString })
          {
            Button {
              open(row.target)
            } label: {
              HubRowView(row: row)
            }.buttonStyle(.plain)
          }
        }
        Button("New message flow…") { open(EditorTarget(.assistantMail)) }
      }
    }
  }

  private func permission(_ item: MessageConnection, sends: Bool) -> some View {
    let supported = sends ? item.supportsSend : item.supportsReceive
    let current = (sends ? draft.send : draft.receive).contains(item.id)
    return VStack(alignment: .leading, spacing: 4) {
      let label = sends ? "Allow sending" : "Allow receiving"
      let value = Binding(
        get: { current },
        set: { value in
          if !value { enabled = false }
          draft.setLimits(
            item.id, sends: sends ? value : draft.send.contains(item.id),
            receives: sends ? draft.receive.contains(item.id) : value)
        })
      switchRow(limit == nil ? label + " · " + item.name : label, value: value)
        .disabled(!supported && !current)
      if !supported {
        Text("Pair this assistant again with the required messaging permission.")
          .font(.callout).foregroundStyle(.secondary)
        Button("Open Cloud Bridge…") { open(EditorTarget(.cloudBridge)) }
      }
    }
  }

  private func switchRow(_ title: String, value: Binding<Bool>) -> some View {
    HStack {
      Text(title)
      Spacer()
      Toggle(title, isOn: value).toggleStyle(.switch).labelsHidden()
    }
    .accessibilityElement(children: .combine)
  }

  private var directionEditor: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "One-way delivery",
        subtitle: "For replies, create a second flow in the opposite direction.",
        systemImage: "paperplane", tint: .indigo
      ) {
        picker("From", value: $from, excluding: to, sending: true)
        picker("To", value: $to, excluding: from)
        if atCapacity {
          Text("Delete an unused message flow before adding another.")
        } else if duplicate {
          Text("This direction already exists. Open it in Flows to make changes.")
        } else if let sender, let recipient {
          Divider()
          Text("Connection permissions").font(.headline)
          Text(
            "Turning off a permission stops every flow that uses it and clears their queued notes."
          )
          .font(.callout).foregroundStyle(.secondary)
          if !original.send.contains(sender.id) {
            Label(
              "Sending is blocked. To change it, review this assistant’s access in Connections.",
              systemImage: "lock"
            )
            .fixedSize(horizontal: false, vertical: true)
          } else {
            permission(sender, sends: true)
          }
          if recipient.id == .draftInbox {
            Text(
              "Review each draft here. Choose the recipient and press Send yourself in Messages or Mail."
            )
            .fixedSize(horizontal: false, vertical: true)
          } else {
            if !original.receive.contains(recipient.id) {
              Label(
                "Receiving is off. Review this assistant’s access in Connections.",
                systemImage: "lock"
              )
              .fixedSize(horizontal: false, vertical: true)
            } else {
              permission(recipient, sends: false)
            }
          }
        }
        Divider()
        switchRow("Enable this direction", value: $enabled)
          .disabled(
            !enabled && (duplicate || flow.map { !draft.permitted($0, in: endpoints) } != false))
        if editing != nil {
          Text("Turning off, changing or deleting this direction clears its queued notes.")
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      if to == .draftInbox {
        if let sender, editing?.enabled == true, original == draft, enabled,
          editing?.sender == sender.id, editing?.recipient == .draftInbox
        {
          AssistantDraftInbox(vm: vm, sender: sender.id)
        } else {
          Text("Save and open this flow to review drafts. Nothing is sent automatically.")
            .font(.callout).foregroundStyle(.secondary)
        }
      } else {
        Text(
          "Ask the receiving assistant to check for notes. "
            + "The sender can share details the receiver can’t read directly. Source permissions stay separate."
        )
        .font(.callout).foregroundStyle(.secondary)
      }
      Text(
        "Notes expire after 24 hours. Each day you can send up to 100 per direction and 512 across this Mac."
      )
      .font(.callout).foregroundStyle(.secondary)
      if (from?.isRemote == true || to?.isRemote == true) && !vm.mailCloudOnline {
        Text("Delivery waits for Cloud Bridge to confirm both connections.")
          .font(.callout).foregroundStyle(.secondary)
      }
      if endpoints.count < 2 {
        Text(
          "Choose an individual assistant. For shared local access, choose Separate access by assistant first."
        )
        HStack {
          Button("Open Local MCP…") { open(EditorTarget(.localMCP)) }
          Button("Open Cloud Bridge…") { open(EditorTarget(.cloudBridge)) }
        }
      }
      if editing != nil {
        Button("Delete flow…", role: .destructive) { removing = true }
          .disabled(original != vm.mailSettings || vm.mailBusy)
      }
    }
    .onChange(of: from) { resetPermissions() }
    .onChange(of: to) { resetPermissions() }
  }

  private func resetPermissions() {
    draft = original
    enabled = false
  }

  private func picker(
    _ title: String, value: Binding<MCPAssistantIdentity?>, excluding other: MCPAssistantIdentity?,
    sending: Bool = false
  ) -> some View {
    Picker(title, selection: value) {
      Text(sending ? "Choose an assistant" : "Choose a destination").tag(MCPAssistantIdentity?.none)
      ForEach(endpoints.filter { $0.id != other && (!sending || $0.id != .draftInbox) }) { item in
        Text(item.name).tag(Optional(item.id))
      }
    }
  }

  private func save(remove: Bool = false) {
    guard !saving, original == vm.mailSettings else { return }
    var next = remove ? original : draft
    if let editing { next.flows.removeAll { $0.id == editing.id } }
    if !remove, limit == nil, let flow { next.flows.append(flow) }
    saving = true
    Task {
      let saved = await vm.saveMail(next, original: original)
      saving = false
      if saved { dismiss() } else { failed = true }
    }
  }
}
