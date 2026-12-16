import IMsgRelayCore
import SwiftUI

struct VoicemailLabelEditor: View {
  @ObservedObject var vm: RelayViewModel
  @Binding var name: String
  @Environment(\.dismiss) private var dismiss
  @State private var saveFailed = false

  private var issue: String? {
    var config = vm.config
    config.voicemailLabel = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return config.voicemailLabelIssue
  }

  var body: some View {
    let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
    VStack(alignment: .leading, spacing: 12) {
      Text("Voicemail label").font(.headline)
      TextField("Voicemail label", text: $name).labelsHidden()
      Text("Existing copies keep their current Gmail label.").foregroundStyle(.secondary)
      if let issue {
        Text(issue).foregroundStyle(.orange)
      } else if saveFailed {
        Text("Couldn’t save the label. Check access to your settings and try again.")
          .foregroundStyle(.orange)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          if vm.saveVoicemailLabel(label) { dismiss() } else { saveFailed = true }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(issue != nil || label == vm.config.voicemailLabel)
      }
    }
    .onChange(of: name) { saveFailed = false }
    .padding(20)
    .frame(width: 400)
  }
}
