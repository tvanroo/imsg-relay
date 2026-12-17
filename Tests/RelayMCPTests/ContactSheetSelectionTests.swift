import RelayReadModel
import Testing

@testable import RelayMCP

struct ContactSheetSelectionTests {
  private func matches(_ returned: [String], ids: [String]?, limit: Int = 9) -> Bool {
    let tiles = returned.enumerated().map { offset, id in
      MCPContactSheetTile(index: offset + 1, id: id, when: nil, title: "", snippet: "")
    }
    return MCPToolValidator.matchesSheet(tiles, ids: ids, limit: limit)
  }

  @Test func requestedPrefixMayOmitUnavailableImagesButCannotSubstituteOthers() {
    let ids = ["first", "middle", "last"]
    #expect(matches(["first", "last"], ids: ids))
    #expect(matches(["middle"], ids: ids, limit: 2))
    #expect(!matches(["last"], ids: ids, limit: 2))
    #expect(!matches(["middle", "first"], ids: ids))
    #expect(!matches(["first", "other"], ids: ids))
    #expect(!matches(["first", "first"], ids: ids))
    #expect(matches(["first", "first"], ids: ["first", "first"]))
    #expect(!matches(["first"], ids: []))
  }

  @Test func recentSheetsRespectCountAndOrder() {
    #expect(matches(["first", "last"], ids: nil, limit: 2))
    #expect(!matches(["first", "last"], ids: nil, limit: 1))
    #expect(!matches(["first", "first"], ids: nil))
    #expect(!matches([], ids: nil))
    let gap = MCPContactSheetTile(index: 2, id: "first", when: nil, title: "", snippet: "")
    #expect(!MCPToolValidator.matchesSheet([gap], ids: nil, limit: 2))
    #expect(!MCPToolValidator.matchesSheet([gap], ids: ["first"], limit: 2))
  }
}
