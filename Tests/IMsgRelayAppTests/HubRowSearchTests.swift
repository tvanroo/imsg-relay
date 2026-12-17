import SwiftUI
import Testing

@testable import IMsgRelayApp

struct HubRowSearchTests {
  private func row(_ index: Int, status: String = "Connected", guidance: String? = nil) -> HubRow {
    HubRow(
      id: "cloud/hidden-row-\(index)", scope: .cloud, icon: "lock.icloud", tint: .teal,
      title: "Messages", detail: "Read only", status: status,
      target: EditorTarget(.cloudBridge, "private-grant-\(index)"),
      destination: "Assistant \(index)", guidance: guidance)
  }

  @Test func searchIncludesGuidanceAcrossOneHundredConnections() {
    var rows = (1...100).map { row($0) }
    rows[3] = row(4, status: "Pending", guidance: "Review the requested sources.")
    rows[99] = row(100, status: "Expired", guidance: "Pair this assistant again.")
    #expect(rows.filter { $0.matches("  REQUESTED sources\n") }.map(\.id) == [rows[3].id])
    #expect(rows.filter { $0.matches("pair this assistant") }.map(\.id) == [rows[99].id])
    #expect(rows.allSatisfy { $0.matches(" \t\n") })
  }

  @Test func searchRetainsVisibleFlowFieldsWithoutExposingInternalIdentifiers() {
    let flow = row(24)
    for query in ["messages", "Assistant 24", "CLOUD", "read only", "Connected", "  messages  "] {
      #expect(flow.matches(query))
    }
    for query in ["hidden-row", "private-grant", "lock.icloud", "Pair this assistant"] {
      #expect(!flow.matches(query))
    }
  }

  @Test func scrollTargetsSurviveOrderAndStatusChanges() {
    let rows = (1...100).map { row($0) }
    let before = HubListEntry.grouped(rows)
    #expect(before.count == 101 && Set(before.map(\.id)).count == 101)
    let changed = [row(72, status: "Expired")] + rows.filter { $0.id != rows[71].id }
    let after = HubListEntry.grouped(changed)
    #expect(after[1].id == before[72].id)
    #expect(HubListEntry.grouped([]).isEmpty)
    #expect(HubListEntry.grouped([rows[42]]).first?.id == before.first?.id)
  }
}
