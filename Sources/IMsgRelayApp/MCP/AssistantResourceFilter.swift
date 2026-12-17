import Foundation
import RelayReadModel

/// Presentation only. Access checks and missing items always use the full catalog.
struct AssistantResourceFilter {
  var query = ""
  var selectedOnly = false

  var active: Bool { selectedOnly || !query.isEmpty }

  func showsControls(count: Int) -> Bool {
    count > 8 || active
  }

  func visibleItems(
    in items: [MCPReaderResource], source: MCPSource, selection: MCPResourceSelection?
  ) -> [MCPReaderResource] {
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard selectedOnly || !search.isEmpty else { return items }
    return items.filter { item in
      if selectedOnly {
        guard let selection, selection.resourceIDs.contains(item.id) else { return false }
        // A saved Safari ID is unchecked if its category is disabled.
        if source == .safari {
          guard let field = item.requiredField, selection.fields.contains(field) else {
            return false
          }
        }
      }
      return search.isEmpty || item.title.localizedCaseInsensitiveContains(search)
    }
  }
}
