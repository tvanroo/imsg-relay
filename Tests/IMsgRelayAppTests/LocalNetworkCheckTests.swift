import Foundation
import RelayCore
import Testing

@testable import IMsgRelayApp

@Suite("Overview Local Network")
struct LocalNetworkCheckTests {
  @Test func relaunchShowsLastCheckWithoutAssumingCurrentAuthorization() throws {
    let id = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: id))
    defer { store.removePersistentDomain(forName: id) }
    var check = LocalNetworkCheck(defaults: store)
    #expect(check.indicator == .neutral)
    let started = check.begin()
    let duplicate = check.begin()
    #expect(started && !duplicate)
    let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    check.finish(.granted, now: stamp)
    #expect(check.indicator == .passed)
    check.finish(.unknown)
    #expect(check.indicator == .passed)
    let restarted = LocalNetworkCheck(defaults: store)
    #expect(restarted.result == nil)
    #expect(restarted.indicator == .passed)
    #expect(restarted.lastSuccess == stamp)
    #expect(restarted.title.contains("Last passed"))
    #expect(!restarted.title.contains("reachable"))
  }

  @Test func onlyExplicitDenialWarnsAndClearsPriorSuccess() throws {
    let id = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: id))
    defer { store.removePersistentDomain(forName: id) }
    var check = LocalNetworkCheck(defaults: store)
    for state in [LocalNetworkPermissionState.unknown, .granted, .unknown, .denied, .granted] {
      let began = check.begin()
      #expect(began)
      #expect(check.indicator == .neutral)
      check.finish(state)
      switch state {
      case .unknown: #expect(check.indicator == .neutral)
      case .granted: #expect(check.indicator == .passed)
      case .denied:
        #expect(check.indicator == .blocked)
        #expect(LocalNetworkCheck(defaults: store).lastSuccess == nil)
      }
    }
  }
}
