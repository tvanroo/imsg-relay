import RelayCore
import SwiftUI

struct ArchiveFlowEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var draft: MultiRelayConfig

  init(vm: RelayViewModel) {
    self.vm = vm
    _draft = State(initialValue: vm.multiConfig)
  }

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Archive flows",
        subtitle:
          "Choose where each source goes. Turning a flow off leaves existing copies in place."
      ) {
        Button("Save flows") {
          if vm.saveArchiveRoutes(draft) { dismiss() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(vm.isRunningPhotosTask || vm.isRunningAdditionalSources || !valid)
      }
      if vm.isRunningPhotosTask || vm.isRunningAdditionalSources {
        Text("Wait for the current transfer to finish before saving.")
      }
      ForEach(ArchiveSource.allCases, id: \.self) { source in
        RelayCard {
          HStack {
            Text(source.rawValue).font(.headline)
            Spacer()
            Toggle(
              "Enabled",
              isOn: Binding(
                get: { draft.isEnabled(source) },
                set: { draft.setArchiveEnabled($0, for: source) })
            )
            .toggleStyle(.switch)
            .disabled(draft.primaryID(for: source) == nil)
          }
          Picker(
            source == .photos ? "Primary" : "Save to",
            selection: Binding(
              get: { draft.primaryID(for: source) ?? "" },
              set: { draft.selectPrimary($0.isEmpty ? nil : $0, for: source) }
            )
          ) {
            Text("None").tag("")
            ForEach(draft.destinations.filter { source.accepts($0.kind) }) { dest in
              Text(dest.name + (dest.enabled ? "" : " (off)")).tag(dest.id)
            }
          }
          if draft.isEnabled(source) && draft.activePrimary(for: source) == nil {
            Text("Choose an enabled destination or turn this flow off.").foregroundStyle(.orange)
          }
          if source == .photos {
            let others = draft.destinations.filter { $0.id != draft.photos.primaryDestinationID }
            if !others.isEmpty {
              Text("Additional copies").font(.subheadline.bold())
              ForEach(others) { destination in
                Toggle(
                  destination.name + (destination.enabled ? "" : " (off)"),
                  isOn: Binding(
                    get: { draft.photos.secondaryDestinationIDs.contains(destination.id) },
                    set: { enabled in
                      draft.photos.secondaryDestinationIDs.removeAll { $0 == destination.id }
                      if enabled { draft.photos.secondaryDestinationIDs.append(destination.id) }
                    }))
              }
            }
            Text(
              "Additional copies require an enabled primary archive. Use Apple Photos settings to run a backfill."
            )
            .foregroundStyle(.secondary)
          }
        }
      }
      Text(
        "Immich accepts photos and videos. Choose file storage for Notes, Voice Memos and Contacts. Run these backups from Mac backups."
      )
      .foregroundStyle(.secondary)
      Button("Cancel") { dismiss() }
    }
  }

  private var valid: Bool {
    ArchiveSource.allCases.allSatisfy {
      !draft.isEnabled($0) || draft.activePrimary(for: $0) != nil
    }
  }
}
