import RelayMCP
import RelayReadModel
import SwiftUI

struct PairingAccessPicker: View {
  let request: CloudPairingRequest
  @ObservedObject var model: RelayMCPViewModel

  private var selection: PairingSelection { model.pairingSelection }

  private var preset: Binding<AssistantPermissionPreset?> {
    Binding(
      get: { selection.customAccess == nil ? selection.preset : nil },
      set: { newValue in
        guard let newValue else { return }
        model.pairingSelection.customAccess = nil
        model.pairingSelection.preset = newValue
        model.pairingSelection.excluded = []
      })
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Picker("Access", selection: preset) {
        if selection.customAccess != nil { Text("Custom").tag(nil as AssistantPermissionPreset?) }
        ForEach(AssistantPermissionPreset.allCases) { preset in
          Text(preset.title).tag(Optional(preset))
        }
      }
      .pickerStyle(.menu)

      if let decision = selection.decision(for: request, policy: model.policy) {
        let available = selection.available.subtracting(decision.unavailable)
        if decision.access.preview { Text("Photo previews may include location.") }
        if decision.access.assistantReceive {
          Text("Read and acknowledge incoming assistant notes.")
        }
        if decision.access.assistantSend {
          Text(
            "Send notes along approved flows and prepare drafts. You press Send for texts and email."
          )
        }
        HStack {
          Text("\(decision.access.sources.count) of \(available.count) available sources").bold()
          Spacer()
          Button("Enable all") { model.pairingSelection.excluded = [] }
          Button("Disable all") { model.pairingSelection.excluded = available }
        }
        Text(
          "Applies to all current items and categories shown below. The assistant may keep results."
        )
        .font(.callout)
        ForEach(MCPSource.allCases.filter(available.contains), id: \.self) { source in
          Toggle(
            isOn: Binding(
              get: { !selection.excluded.contains(source) },
              set: { enabled in
                if enabled {
                  model.pairingSelection.excluded.remove(source)
                } else {
                  model.pairingSelection.excluded.insert(source)
                }
              }
            )
          ) {
            HStack {
              Text(source.displayName)
              Spacer()
              Text(level(source, decision)).foregroundStyle(.secondary)
            }
          }
        }
        if !decision.selections.isEmpty {
          DisclosureGroup("Review included items") {
            ForEach(MCPSource.allCases.filter(decision.selections.keys.contains), id: \.self) {
              source in
              Text(source.displayName).bold()
              Text((selection.catalog?[source] ?? []).map(\.title).joined(separator: ", "))
                .font(.callout).foregroundStyle(.secondary)
            }
          }
        }
        if !decision.unavailable.isEmpty {
          Text(
            "Needs setup or a smaller selection in AI Assistants · "
              + decision.unavailable.map(\.displayName).sorted().joined(separator: ", ")
          )
          .foregroundStyle(.orange)
        }
        if !decision.canApprove {
          Text("Choose at least one source or an available notes permission.").foregroundStyle(
            .orange)
        }
      } else {
        ProgressView("Checking available sources…").controlSize(.small)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .disabled(model.isCloudBusy)
  }

  private func level(_ source: MCPSource, _ decision: PairingDecision) -> String {
    guard decision.access.sources.contains(source) else { return "Off" }
    guard let choice = decision.selections[source] else { return "Read" }
    let detail = choice.canReadContent ? "Full content" : "Search"
    return "\(detail) · \(choice.resourceIDs.count) selected"
  }
}
