import RelayReadModel
import SwiftUI

/// Keep the approved title selected across a Books annotation store replacement.
/// Only the last component of a book ID depends on the annotation store.
struct BookAccessChoices {
  let items: [MCPReaderResource]
  let replacements: [String: String]

  init(source: MCPSource, catalog: [MCPReaderResource], selection: MCPResourceSelection?) {
    guard source == .books else {
      items = catalog
      replacements = [:]
      return
    }
    let saved = Dictionary(grouping: selection?.resourceIDs ?? [], by: Self.asset)
    var updates: [String: String] = [:]
    items = catalog.map { current in
      let available = !current.id.hasSuffix("-none")
      if let asset = Self.asset(current.id), let matches = saved[asset], matches.count == 1,
        let prior = matches.first, prior != current.id
      {
        if available { updates[prior] = current.id }
        return MCPReaderResource(id: prior, title: current.title, requiredField: "library")
      }
      if !available {
        return MCPReaderResource(id: current.id, title: current.title, requiredField: "library")
      }
      return current
    }
    replacements = updates
  }

  // Row number plus the digest of the library and immutable asset ID. Never match by title.
  private static func asset(_ id: String) -> Substring? {
    guard let split = id.lastIndex(of: "-") else { return nil }
    let prefix = id[..<split]
    guard let first = prefix.firstIndex(of: "-"), let pk = Int64(prefix[..<first]), pk > 0,
      prefix[first...].utf8.count == 65
    else { return nil }
    return prefix
  }

  func replace(_ id: String, in selection: inout MCPResourceSelection) {
    guard let next = replacements[id], selection.resourceIDs.remove(id) != nil else { return }
    selection.resourceIDs.insert(next)
  }
}

struct BookAccessNotice: View {
  let title: String
  let canUpdate: Bool
  let fields: Set<String>
  let update: () -> Void

  private var action: String {
    if !fields.contains("notes") { return "Allow current highlights" }
    if !fields.contains("highlights") { return "Allow current notes" }
    return "Allow current notes and highlights"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(fields.contains("library") ? "Book details only." : "Access is paused for this book.")
      if canUpdate {
        Text("Books changed its notes library. Choose what to allow, then save access.")
        Button(action, action: update)
          .accessibilityLabel(action + " for " + title)
      } else {
        Text("Open Books and let it sync, then refresh this list.")
      }
    }
    .font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
  }
}
