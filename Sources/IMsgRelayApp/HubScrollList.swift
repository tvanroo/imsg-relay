import SwiftUI

/// Header and row anchors must remain stable across renames, regrouping and status changes.
enum HubListEntry: Identifiable {
  case header(HubScope, Int)
  case item(HubRow)

  var id: String {
    switch self {
    case .header(let scope, _): "section/" + scope.rawValue
    case .item(let row): row.id
    }
  }

  static func grouped(_ rows: [HubRow]) -> [Self] {
    let groups = Dictionary(grouping: rows, by: \.scope)
    return HubScope.allCases.flatMap { scope -> [Self] in
      guard scope != .all, let items = groups[scope] else { return [] }
      return [.header(scope, items.count)] + items.map(Self.item)
    }
  }
}

struct HubScrollList<Content: View>: View {
  let rows: [HubRow]
  @Binding var position: String?
  var query = ""
  var scope: HubScope = .all
  var groupByScope = true
  private var entries: [HubListEntry] {
    groupByScope ? HubListEntry.grouped(rows) : rows.map(HubListEntry.item)
  }
  @ViewBuilder let content: (HubListEntry) -> Content

  // Persist only the first visible row when leaving, not a pixel offset or every scroll event.
  @State private var current: String?

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(entries) { entry in
            content(entry)
              .id(entry.id)
              .background {
                GeometryReader { geometry in
                  let top = geometry.frame(in: .scrollView).minY
                  Color.clear.preference(
                    key: FirstHubRow.self,
                    value: top >= -1 ? HubAnchor(id: entry.id, top: top) : nil)
                }
              }
          }
        }
      }
      .onPreferenceChange(FirstHubRow.self) { visible in
        if let visible { current = visible.id }
      }
      .onAppear {
        if let position { proxy.scrollTo(position, anchor: .top) }
      }
      .onChange(of: query) { showFirst(in: proxy) }
      .onChange(of: scope) { showFirst(in: proxy) }
      .onDisappear { position = current }
    }
  }

  private func showFirst(in proxy: ScrollViewProxy) {
    if let id = entries.first?.id {
      proxy.scrollTo(id, anchor: .top)
    }
  }
}

private struct HubAnchor: Equatable, Sendable {
  let id: String
  let top: CGFloat
}

private enum FirstHubRow: PreferenceKey {
  static let defaultValue: HubAnchor? = nil
  static func reduce(value: inout HubAnchor?, nextValue: () -> HubAnchor?) {
    if let next = nextValue(), next.top < (value?.top ?? .infinity) { value = next }
  }
}
