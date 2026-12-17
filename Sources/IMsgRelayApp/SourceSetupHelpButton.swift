import Foundation
import SwiftUI

struct SourceSetupGuide: Identifiable, Sendable {
  struct Section: Identifiable, Sendable {
    let id: String
    let title: String
    let steps: [String]
  }

  struct Reference: Sendable {
    let label: String
    let url: String
  }

  let id: String
  let title: String
  let description: String
  let webPage: String?
  var availabilityTitle: String? = nil
  let sections: [Section]
  let references: [Reference]
}

struct SourceSetupHelpButton: View {
  let sourceID: String
  @State private var selected: SourceSetupGuide?

  var body: some View {
    if let guide = SourceSetupGuide.all[sourceID] {
      Button("Setup guide", systemImage: "questionmark.circle") {
        selected = guide
      }
      .accessibilityLabel("Open iPhone and Mac setup guide for \(guide.title)")
      .accessibilityIdentifier("source.guide.\(guide.id)")
      .help("Check \(guide.title) on iPhone and Mac")
      .sheet(item: $selected) { guide in
        SourceSetupSheet(guide: guide)
      }
    }
  }
}

private struct SourceSetupSheet: View {
  let guide: SourceSetupGuide
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    ScrollViewReader { proxy in
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 8) {
          Text(guide.availabilityTitle ?? "Set up \(guide.title)")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
          Text(guide.description)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Menu("Go to section") {
            ForEach(guide.sections) { section in
              Button(section.title) {
                proxy.scrollTo(section.id, anchor: .top)
              }
            }
            Button("Further reading") {
              proxy.scrollTo("references", anchor: .top)
            }
          }
          .fixedSize()
        }
        .padding(20)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 24) {
            ForEach(guide.sections) { section in
              instructions(section)
                .id(section.id)
            }
            references.id("references")
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(20)
          .textSelection(.enabled)
        }
        Divider()
        HStack {
          if let webPage = guide.webPage, let url = URL(string: webPage) {
            Link("Read on mac-relay.com", destination: url)
          }
          Spacer()
          Button("Done") { dismiss() }
            .keyboardShortcut(.defaultAction)
        }
        .padding()
      }
    }
    .onExitCommand { dismiss() }
    .controlSize(.regular)
    .font(.body)
    .frame(minWidth: 380, idealWidth: 550, maxWidth: 740, minHeight: 350, idealHeight: 570)
  }

  private func instructions(_ section: SourceSetupGuide.Section) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(section.title).font(.headline).accessibilityAddTraits(.isHeader)
      ForEach(section.steps.indices, id: \.self) { index in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
          Text(section.steps[index]).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
  }

  private var references: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Further reading").font(.headline).accessibilityAddTraits(.isHeader)
      ForEach(guide.references, id: \.url) { reference in
        if let url = URL(string: reference.url) {
          Link(reference.label, destination: url)
        }
      }
    }
  }
}

#Preview {
  SourceSetupHelpButton(sourceID: "call_history").padding()
}
