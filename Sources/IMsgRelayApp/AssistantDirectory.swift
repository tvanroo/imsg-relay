import RelayMCP
import RelayReadModel
import SwiftUI

extension RelayMCPViewModel {
  func refreshAssistantDirectory() async {
    await refreshHarnesses()
    guard isCloudDeviceBound, !isSystemSleeping, !isTornDown, !Task.isCancelled,
      !isCloudBusy, cloudStatusRequest == nil
    else { return }
    await refreshCloudStatus()
  }

  var messagingLabels: [String: String] {
    messageConnections.reduce(into: [:]) { labels, connection in
      labels[connection.hubID] = mailSettings.summary(connection.id)
    }
  }

  func assistantRows(immich: String?, flows: Bool = false) -> [HubRow] {
    var rows: [HubRow] = []
    func names(_ sources: Set<MCPSource>) -> String {
      guard !sources.isEmpty else { return "No sources" }
      return MCPSource.allCases.filter { sources.contains($0) }.map { source in
        if source == .immich {
          return immich ?? "Immich (unavailable)"
        }
        return source.displayName
      }.joined(separator: ", ")
    }
    for detection in harnessDetections {
      let harness = detection.harness
      let installed = detection.status == .configured
      guard installed || receiptsByHarness[harness] != nil else { continue }
      let effective = effectiveLocalSources(for: harness)
      let messaging =
        localIdentity(for: harness).map {
          mailSettings.send.contains($0) || mailSettings.receive.contains($0)
        } ?? false
      rows.append(
        .localAssistant(
          id: harness.rawValue, name: harness.displayName, installed: installed,
          sources: effective.isEmpty ? nil : names(effective), flows: flows, messaging: messaging))
    }
    let now = Date()
    for grant in grants {
      let access = assistantAccess(for: grant, at: now)
      guard access.state != .unavailable else { continue }
      rows.append(
        .cloudAssistant(
          access, sources: names(access.allowed), bridge: cloudStatus, flows: flows))
    }
    return rows
  }

  var cloudStatus: String {
    if isUsingMockCloudClient { return "Preview" }
    if !isCloudDeviceBound { return "Set up" }
    if !cloudState.cloudBridgeEnabled { return "Off" }
    return shouldRunCloudTunnel && isTunnelConnected ? "Connected" : "Offline"
  }
}

struct AssistantDirectory: View {
  let rows: [HubRow]
  let messaging: [String: String]
  var browserStep: BrowserPairingStep?
  var roles: [String: AssistantRoleTarget] = [:]
  var saveRole: ((AssistantRoleTarget, String) async -> Bool)?
  @State private var editingRole: AssistantRoleTarget?
  @Binding var query: String
  @Binding var scope: HubScope
  @Binding var position: String?
  let open: (EditorTarget) -> Void

  static func filtered(
    _ rows: [HubRow], scope: HubScope, query: String, roles: [String: AssistantRoleTarget] = [:]
  ) -> [HubRow] {
    rows.compactMap { row in
      guard scope == .all || row.scope == scope else { return nil }
      var labeled = row
      if let role = roles[row.id]?.role {
        labeled.guidance = ["Role · " + role, row.guidance].compactMap { $0 }.joined(
          separator: "\n")
      }
      return labeled.matches(query) ? labeled : nil
    }
  }

  var body: some View {
    let visible = Self.filtered(rows, scope: scope, query: query, roles: roles)
    VStack(alignment: .leading, spacing: 14) {
      RelayPageHeader(
        title: "AI Assistants",
        subtitle: "Choose what each assistant can read and who it can message."
      ) {
        Menu {
          Button("Local access…") { open(EditorTarget(.localMCP)) }
          Button("Cloud Bridge…") { open(EditorTarget(.cloudBridge)) }
        } label: {
          Label("Connect assistant", systemImage: "plus")
        }.menuStyle(.button).buttonStyle(.borderedProminent).fixedSize()
      }
      if let browserStep { BrowserPairingNotice(step: browserStep) }
      HStack {
        Picker("Show assistants", selection: $scope) {
          ForEach([HubScope.all, .local, .cloud], id: \.self) { group in
            Text(group.rawValue).tag(group)
          }
        }.pickerStyle(.segmented).labelsHidden().fixedSize()
        TextField("Search assistants", text: $query).textFieldStyle(.roundedBorder)
          .frame(maxWidth: 245)
      }
      if rows.isEmpty && browserStep != nil {
        Spacer(minLength: 0)
      } else if visible.isEmpty {
        VStack(spacing: 10) {
          Image(systemName: rows.isEmpty ? "sparkles" : "magnifyingglass")
            .font(.largeTitle).foregroundStyle(.secondary)
          Text(rows.isEmpty ? "Connect your first assistant" : "No matching assistants").font(
            .headline)
          if rows.isEmpty {
            Text(
              "Use Local MCP for apps on this Mac or Cloud Bridge for web and mobile assistants."
            )
            .foregroundStyle(.secondary).multilineTextAlignment(.center)
          } else {
            Button("Show all assistants") {
              query = ""
              scope = .all
            }
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        HubScrollList(rows: visible, position: $position, query: query, scope: scope) { entry in
          switch entry {
          case .header(let group, let count):
            HStack {
              Text(group.rawValue).font(.headline)
              Text(String(count)).foregroundStyle(.secondary)
            }.padding(.top, 6)
          case .item(let row):
            HStack(spacing: 10) {
              Button {
                open(row.target)
              } label: {
                HubRowView(row: row)
              }
              .buttonStyle(.plain).accessibilityHint("Review access for this assistant")
              VStack(alignment: .trailing, spacing: 5) {
                if let target = roles[row.id], saveRole != nil {
                  Button(target.role == nil ? "Add role…" : "Edit role…") { editingRole = target }
                    .accessibilityLabel(
                      (target.role == nil ? "Add role for " : "Edit role for ") + row.title)
                }
                if let label = messaging[row.id] {
                  Button {
                    open(EditorTarget(.assistantMail, row.id))
                  } label: {
                    Label("Messaging", systemImage: "bubble.left.and.bubble.right")
                  }.help(label).accessibilityLabel("Messaging for " + row.title + ", " + label)
                }
              }
            }
          }
        }
      }
      Divider()
      HStack {
        Button("Local access") { open(EditorTarget(.localMCP)) }
        Button("Cloud Bridge") { open(EditorTarget(.cloudBridge)) }
      }
    }.padding(22).frame(maxWidth: 1024, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(nsColor: .windowBackgroundColor))
      .sheet(item: $editingRole) { target in
        if let saveRole {
          AssistantRoleEditor(target: target, save: saveRole)
        }
      }
  }
}
