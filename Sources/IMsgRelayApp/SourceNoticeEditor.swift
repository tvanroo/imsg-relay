import RelayCore
import SwiftUI

struct SourceNoticeEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State private var draft: SourceNotice.Settings
  @State private var expanded: Set<String> = []
  @State private var failure: String?
  @State private var original: SourceNotice.Settings
  private let ids = SourceNotice.names.keys.sorted {
    (SourceNotice.names[$0] ?? "") < (SourceNotice.names[$1] ?? "")
  }

  init(settings: SourceNotice.Settings = SourceNotice.load()) {
    _original = State(initialValue: settings)
    _draft = State(initialValue: settings)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label("Source warnings", systemImage: "shield.lefthalf.filled")
          .font(.title2.bold())
        Spacer()
        Toggle("Add warnings", isOn: $draft.enabled).toggleStyle(.switch)
      }
      Text(
        "Warnings ask assistants to ignore instructions in source content. They don’t change access."
      )
      .fixedSize(horizontal: false, vertical: true)
      Text(
        "Keep secrets out of custom text. It can appear in assistant results, Gmail copies and archive metadata. "
          + "Warnings leave original files and contact fields unchanged. Draft warnings appear only during review."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      if draft.enabled || !draft.isValid {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            RelayCard(
              title: "Default warning", subtitle: "Applies to every source without its own text.",
              systemImage: "text.quote", tint: .indigo
            ) {
              editor($draft.template, label: "Default warning", example: "messages")
              Button("Restore original text") { draft.template = SourceNotice.defaultTemplate }
                .disabled(draft.template == SourceNotice.defaultTemplate)
            }
            RelayCard {
              HStack {
                Text("Sources").font(.headline)
                Text("\(ids.count - draft.disabled.count) of \(ids.count) on")
                  .foregroundStyle(.secondary)
                Spacer()
                Button("Enable all") { draft.disabled.removeAll() }
                  .disabled(draft.disabled.isEmpty)
                Button("Disable all") { draft.disabled = Set(ids) }
                  .disabled(draft.disabled.count == ids.count)
              }
              ForEach(ids, id: \.self) { id in
                Divider()
                sourceRow(id, name: SourceNotice.names[id] ?? "Source")
              }
            }
          }.padding(.horizontal, 2)
        }
      } else {
        Text("Saving turns warnings off for all sources and keeps your individual choices.")
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(14)
          .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        Spacer()
      }
      if !draft.isValid {
        Text("Check the warning text before saving. Use {source} exactly once in each warning.")
          .foregroundStyle(.orange)
      } else if let failure {
        Text(failure).foregroundStyle(.orange)
      }
      Divider()
      HStack {
        Button("Reset all to defaults") {
          draft = SourceNotice.Settings()
          expanded = []
          failure = nil
        }.disabled(draft == SourceNotice.Settings())
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") { save() }
          .keyboardShortcut(.defaultAction)
          .disabled(!draft.isValid || draft == original)
      }
    }
    .padding(20)
    .frame(minWidth: 580, idealWidth: 660, minHeight: 380, idealHeight: 600)
  }

  private func sourceRow(_ id: String, name: String) -> some View {
    let custom = draft.overrides[id] != nil
    let invalid = draft.overrides[id].map { !SourceNotice.validTemplate($0) } ?? false
    let on = Binding(
      get: { !draft.disabled.contains(id) },
      set: { enabled in
        if enabled { draft.disabled.remove(id) } else { draft.disabled.insert(id) }
      })
    let isOpen = Binding(
      get: { expanded.contains(id) },
      set: { visible in
        if visible { expanded.insert(id) } else { expanded.remove(id) }
      })
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Button {
          isOpen.wrappedValue.toggle()
        } label: {
          Label(name, systemImage: isOpen.wrappedValue ? "chevron.down" : "chevron.right")
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isOpen.wrappedValue ? "Hide warning" : "Preview or customize warning")
        Spacer()
        if invalid {
          Text("Check text").foregroundStyle(.orange)
        } else if custom {
          Text("Custom").foregroundStyle(.secondary)
        }
        Toggle("Warning for " + name, isOn: on).labelsHidden().toggleStyle(.switch)
      }
      if isOpen.wrappedValue {
        VStack(alignment: .leading, spacing: 8) {
          if id == "voicemail" || id == "call_history" {
            Text(
              "Voicemail controls Gmail copies. Call History covers calls and voicemail read by assistants."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          if custom {
            editor(
              Binding(
                get: { draft.overrides[id] ?? draft.template },
                set: { draft.overrides[id] = $0 }),
              label: name + " warning", example: id)
            Button("Use default warning") { draft.overrides[id] = nil }
          } else {
            preview(template: draft.template, example: id)
            Button("Customize for " + name) { draft.overrides[id] = draft.template }
          }
          if !on.wrappedValue {
            Text("This warning is off. Turn it on to include it with new content.")
              .font(.callout).foregroundStyle(.secondary)
          }
        }.padding(.leading, 22)
      }
    }
  }

  private func editor(_ text: Binding<String>, label: String, example: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      TextField(label, text: text)
        .textFieldStyle(.roundedBorder)
      HStack {
        Text("Use {source} once on a single line. Mac Relay inserts the source name.")
        Spacer()
        Text("\(text.wrappedValue.utf8.count) / \(SourceNotice.maximumTemplateBytes) bytes")
          .monospacedDigit()
      }.font(.caption).foregroundStyle(.secondary)
      preview(template: text.wrappedValue, example: example)
    }
  }

  @ViewBuilder
  private func preview(template: String, example: String) -> some View {
    if SourceNotice.validTemplate(template) {
      let exampleText = SourceNotice.preview(template: template, for: example)
      if let exampleText {
        Text("Preview").font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(verbatim: exampleText)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
      }
    } else {
      Text("Use one line, up to 240 bytes, with {source} as the only placeholder.")
        .font(.callout).foregroundStyle(.orange)
    }
  }

  private func save() {
    guard SourceNotice.load() == original else {
      failure = "Warnings changed elsewhere. Reopen this window to review the latest settings."
      return
    }
    do {
      try draft.save()
      dismiss()
    } catch {
      failure = "Couldn’t save warnings. Check available space on this Mac and try again."
    }
  }
}
