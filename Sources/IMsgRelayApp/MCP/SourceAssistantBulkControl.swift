import RelayReadModel
import SwiftUI

struct SourceAssistantBulkControl: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let source: MCPSource
  let rows: [SourceAssistantRow]
  let filtered: Bool
  @State private var review: SourceAssistantBulk?
  @State private var notice: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Button(filtered ? "Enable shown…" : "Enable all…") {
        notice = nil
        review = SourceAssistantBulk(source: source, rows: rows, model: mcpVM)
      }
      .disabled(
        rows.isEmpty || mcpVM.isCloudBusy || mcpVM.harnessBusyID != nil || mcpVM.mailBusy
          || mcpVM.accessLimit(source, remote: false) == .off
      )
      .accessibilityHint("Review read access for the listed assistants only")
      if let notice { Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true) }
    }
    .sheet(item: $review) { plan in
      SourceAssistantBulkReview(mcpVM: mcpVM, plan: plan) { message in
        notice = message
        review = nil
      }
    }
    .onChange(of: source) { notice = nil }
  }
}

private struct SourceAssistantBulkReview: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  let plan: SourceAssistantBulk
  let finish: (String?) -> Void
  @State private var items: AssistantDraft
  @State private var saving = false
  @State private var completed: Int?

  init(mcpVM: RelayMCPViewModel, plan: SourceAssistantBulk, finish: @escaping (String?) -> Void) {
    self.mcpVM = mcpVM
    self.plan = plan
    self.finish = finish
    _items = State(initialValue: plan.itemsDraft)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Share \(plan.source.displayName) with assistants").font(.title2.bold())
      Text(
        "Applies the source setting to the assistants below. Stricter Cloud Bridge limits still apply. "
          + "No new image previews, messaging or saved copies."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          ForEach(plan.entries) { entry in
            VStack(alignment: .leading, spacing: 3) {
              Text(verbatim: entry.row.name).fontWeight(.medium)
              Text(description(entry)).foregroundStyle(.secondary)
            }
          }
          if plan.changes.contains(where: { $0.setup != nil }) {
            Text(
              "Update setup changes the local connection settings. Restart those assistants after saving."
            )
            .font(.callout)
          }
          if !plan.needsItems.isEmpty {
            Divider()
            Text("Choose once for assistants marked New selection").font(.headline)
            Text("Choose at least one item and any required categories.")
              .font(.callout).foregroundStyle(.secondary)
            AssistantSourcePicker(
              source: plan.source, maximum: items.level(plan.source), draft: $items,
              bookmarks: plan.original.folderBookmarks, saved: nil,
              contactsAllowed: false, chooseItemsOnly: true)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.disabled(saving || completed != nil)
      Divider()
      if let completed {
        Text(
          "Saved \(completed) of \(plan.changes.count). Couldn’t confirm the change for \(plan.changes[completed].row.name). "
            + "Review that assistant before retrying. Later assistants were skipped."
        )
        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      } else if !saving && mcpVM.policy != plan.original {
        Text("Permissions changed. Close and reopen this review.").foregroundStyle(.orange)
      }
      HStack {
        if saving { ProgressView("Saving access…").controlSize(.small) }
        Spacer()
        Button(completed == nil && !plan.changes.isEmpty ? "Cancel" : "Close") { finish(nil) }
          .disabled(saving).keyboardShortcut(.cancelAction)
        if completed == nil && !plan.changes.isEmpty {
          Button("Enable for \(plan.changes.count)") { apply() }
            .buttonStyle(.borderedProminent)
            .disabled(saving || mcpVM.policy != plan.original || !plan.canApply(items))
        }
      }
    }
    .padding(20).frame(width: 550, height: 530)
    .interactiveDismissDisabled(saving)
  }

  private func description(_ entry: SourceAssistantBulk.Entry) -> String {
    let route = entry.isCloud ? "Cloud" : "Local"
    guard entry.target != nil else { return "\(route) · Unchanged · \(entry.reason)" }
    let level = plan.source.isExpanded ? entry.level.title : "Read only"
    let update = entry.setup == nil ? "" : " · Update setup"
    guard plan.source.isExpanded else { return "\(route) · \(level)" + update }
    let items =
      entry.existing?.selections[plan.source] == nil ? "New selection" : "Keep current selection"
    return "\(route) · \(level) · \(items)" + update
  }

  private func apply() {
    guard !saving else { return }
    saving = true
    Task {
      let count = await mcpVM.applySourceBulk(plan, items: items)
      saving = false
      if count < plan.changes.count {
        completed = count
      } else {
        let restart =
          plan.changes.contains { $0.setup != nil } ? " Restart updated assistants." : ""
        finish("Updated \(count)." + restart)
      }
    }
  }
}
