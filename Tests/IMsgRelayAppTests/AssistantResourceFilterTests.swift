import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct AssistantResourceFilterTests {
  private let folders = (1...100).map {
    MCPReaderResource(id: String($0), title: "Folder \($0)")
  }

  @Test func refreshPreservesFiltersAndKeepsHiddenSelections() {
    let filter = AssistantResourceFilter(query: "  fOLder 9 ", selectedOnly: true)
    let selection = MCPResourceSelection(resourceIDs: ["1", "9", "98", "99", "unavailable"])
    let visible = filter.visibleItems(in: folders, source: .folders, selection: selection)
    #expect(visible.map(\.id) == ["9", "98", "99"])
    let refreshed = Array(folders.suffix(3))
    #expect(filter.showsControls(count: refreshed.count))
    let remaining = filter.visibleItems(in: refreshed, source: .folders, selection: selection)
    #expect(remaining.map(\.id) == ["98", "99"])
    #expect(selection.resourceIDs == ["1", "9", "98", "99", "unavailable"])
  }

  @Test func deselectingLastItemOffersResetEvenAfterCatalogShrinks() {
    let filter = AssistantResourceFilter(selectedOnly: true)
    var selection = MCPResourceSelection(resourceIDs: ["1"])
    let items = Array(folders.prefix(2))
    #expect(filter.visibleItems(in: items, source: .mail, selection: selection) == [items[0]])
    selection.resourceIDs.removeAll()
    #expect(filter.visibleItems(in: items, source: .mail, selection: selection).isEmpty)
    #expect(filter.active && filter.showsControls(count: items.count))
    let cleared = AssistantResourceFilter()
    #expect(!cleared.showsControls(count: items.count))
    #expect(cleared.visibleItems(in: items, source: .mail, selection: selection) == items)
    #expect(selection.resourceIDs.isEmpty)
  }

  @Test func unmatchedQueryCanBeClearedWithoutAddingAccess() {
    let filter = AssistantResourceFilter(query: "absent")
    #expect(filter.visibleItems(in: folders, source: .mail, selection: nil).isEmpty)
    #expect(filter.active && filter.showsControls(count: 1))
    let cleared = AssistantResourceFilter()
    #expect(cleared.showsControls(count: folders.count))
    #expect(cleared.visibleItems(in: folders, source: .mail, selection: nil) == folders)
  }

  @Test func selectedOnlyMatchesSafariCheckboxesAndKeepsSameNamedChoicesDistinct() {
    let history = MCPReaderResource(id: "1", title: "Work", requiredField: "history")
    let tabs = MCPReaderResource(id: "2", title: "Work", requiredField: "tabs")
    var selection = MCPResourceSelection(resourceIDs: ["1", "2"])
    selection.fields = ["tabs"]
    let filter = AssistantResourceFilter(query: "work", selectedOnly: true)
    let visible = filter.visibleItems(in: [history, tabs], source: .safari, selection: selection)
    #expect(visible == [tabs])
  }
}
