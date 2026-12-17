import RelayMCP
import RelayReadModel
import SwiftUI

struct AssistantRoleTarget: Identifiable, Equatable {
  let connection: MessageConnection
  let role: String?

  var id: MCPAssistantIdentity { connection.id }

  static func available(
    connections: [MessageConnection], settings: AssistantMailSettings
  ) -> [String: Self] {
    let byID = Dictionary(grouping: connections, by: \.id)
    let byRow = Dictionary(grouping: connections, by: \.hubID)
    return connections.reduce(into: [:]) { result, item in
      guard item.id != .draftInbox, !item.hubID.isEmpty,
        byID[item.id]?.count == 1, byRow[item.hubID]?.count == 1
      else { return }
      result[item.hubID] = Self(connection: item, role: settings.roles[item.id])
    }
  }

  func updated(
    _ value: String, settings: AssistantMailSettings, connections: [MessageConnection]
  ) -> AssistantMailSettings? {
    // Never transfer a role to a replacement connection with the same name or hub row.
    guard Self.available(connections: connections, settings: settings)[connection.hubID] == self
    else { return nil }
    var draft = settings
    guard draft.setRole(value, for: id) else { return nil }
    return draft
  }
}

extension RelayMCPViewModel {
  var assistantRoleTargets: [String: AssistantRoleTarget] {
    AssistantRoleTarget.available(connections: messageConnections, settings: mailSettings)
  }

  func saveAssistantRole(_ target: AssistantRoleTarget, _ value: String) async -> Bool {
    let original = mailSettings
    guard mailReady, !mailBusy, !isTornDown,
      let next = target.updated(value, settings: original, connections: messageConnections)
    else { return false }
    return await saveMail(next, original: original)
  }
}

struct AssistantRoleEditor: View {
  let target: AssistantRoleTarget
  let save: (AssistantRoleTarget, String) async -> Bool
  @Environment(\.dismiss) private var dismiss
  @State private var value: String
  @State private var saving = false
  @State private var failed = false

  init(target: AssistantRoleTarget, save: @escaping (AssistantRoleTarget, String) async -> Bool) {
    self.target = target
    self.save = save
    _value = State(initialValue: target.role ?? "")
  }

  var body: some View {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let role = AssistantMailRole.normalized(trimmed)
    let invalid = !trimmed.isEmpty && role == nil
    VStack(alignment: .leading, spacing: 12) {
      Text("Assistant role").font(.title2.weight(.semibold))
      Text(verbatim: target.connection.name).font(.headline)
      TextField("Optional role", text: $value, prompt: Text("For example, travel planner"))
        .textFieldStyle(.roundedBorder)
      Text(
        "With a flow on, this assistant sees its role when it checks its destinations or inbox. "
          + "Assistants on that flow can see it too. A role doesn’t change access or start a task."
      ).foregroundStyle(.secondary)
      if target.role != nil {
        Text("Clear the field and save to remove the role.").foregroundStyle(.secondary)
      }
      if invalid {
        Text("Use one short line without special formatting, up to 160 bytes.")
          .foregroundStyle(.orange)
      } else if failed {
        Text("Couldn’t confirm the change. Close this window and reopen the role to check it.")
          .foregroundStyle(.orange)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(saving ? "Saving…" : "Save") {
          saving = true
          Task { @MainActor in
            let success = await save(target, trimmed)
            saving = false
            if success { dismiss() } else { failed = true }
          }
        }
        .disabled(invalid || role == target.role)
        .keyboardShortcut(.defaultAction)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(20)
    .frame(width: 435)
    .disabled(saving)
    .interactiveDismissDisabled(saving)
  }
}
