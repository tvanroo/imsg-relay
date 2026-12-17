import RelayReadModel
import Testing

@testable import IMsgRelayApp

struct BookAccessChoicesTests {
  private let book = "1-" + String(repeating: "a", count: 64)
  private let prior = String(repeating: "b", count: 64)
  private let next = String(repeating: "c", count: 64)

  @Test func reviewNewAnnotationsWithoutLosingATitleOrChangingSavedChecks() throws {
    let old = book + "-" + prior
    let new = book + "-" + next
    let catalog = [MCPReaderResource(id: new, title: "Daily")]
    let saved = MCPResourceSelection(
      resourceIDs: [old], fields: ["library", "notes", "highlights"], canReadContent: true)
    let choices = BookAccessChoices(source: .books, catalog: catalog, selection: saved)
    let item = try #require(choices.items.first)
    #expect(item.id == old)
    #expect(
      SourceSampleKind.options(
        for: .books, selection: saved, resource: item, contactsAllowed: false) == [.library])
    var draft = AssistantDraft()
    draft.selections[.books] = saved
    draft.selections[.books]?.resourceIDs.insert("unavailable")
    draft.removeUnavailableResources(for: .books, catalog: choices.items)
    #expect(draft.selections[.books] == saved)
    var selection = saved
    choices.replace(old, in: &selection)
    #expect(selection.resourceIDs == [new])
    #expect(selection.fields == saved.fields)
    let updated = BookAccessChoices(source: .books, catalog: catalog, selection: selection)
    #expect(updated.items == catalog)
    #expect(
      SourceSampleKind.options(
        for: .books, selection: selection, resource: catalog[0], contactsAllowed: false)
        == [.library, .highlights, .notes])
    #expect(saved.resourceIDs == [old])
    selection.resourceIDs = []
    choices.replace(old, in: &selection)
    #expect(selection.resourceIDs.isEmpty)
  }

  @Test func unavailableNotesOrReusedLibraryRowCannotInheritAccess() throws {
    let old = book + "-" + prior
    let saved = MCPResourceSelection(resourceIDs: [old], fields: ["notes"])
    let unavailable = MCPReaderResource(id: book + "-none", title: "Daily")
    let other = MCPReaderResource(id: "1-" + next + "-" + prior, title: "Daily")
    let catalog = [unavailable, other]
    let choices = BookAccessChoices(source: .books, catalog: catalog, selection: saved)
    #expect(choices.items.map(\.id) == [old, other.id])
    #expect(choices.replacements.isEmpty)
    for item in choices.items {
      #expect(
        SourceSampleKind.options(
          for: .books, selection: saved, resource: item, contactsAllowed: false
        ).isEmpty)
    }
    let unselected = BookAccessChoices(source: .books, catalog: catalog, selection: nil)
    #expect(unselected.items.map(\.id) == [unavailable.id, other.id])
    #expect(BookAccessChoices(source: .mail, catalog: catalog, selection: saved).items == catalog)
  }
}
