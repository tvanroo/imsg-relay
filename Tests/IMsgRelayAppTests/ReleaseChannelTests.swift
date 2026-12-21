import Foundation
import Sparkle
import Testing

@testable import IMsgRelayApp

@MainActor
struct ReleaseChannelTests {
  @Test func stableByDefaultAndSurvivesRestart() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delegate = ChannelDelegate(defaults: defaults)
    #expect(delegate.responds(to: NSSelectorFromString("allowedChannelsForUpdater:")))
    #expect(delegate.feed == nil)
    #expect(delegate.channel == .stable)
    #expect(delegate.allowed.isEmpty)
    #expect(delegate.responds(to: NSSelectorFromString("feedURLStringForUpdater:")))
    delegate.channel = .development
    let restarted = ChannelDelegate(defaults: defaults)
    #expect(restarted.allowed == ["development"])
    #expect(
      restarted.feed
        == "https://raw.githubusercontent.com/tvanroo/imsg-relay/refs/heads/bark/development-feed/appcast-development.xml"
    )
    restarted.channel = .stable
    #expect(delegate.allowed.isEmpty)
    defaults.set("unrecognized", forKey: "MacRelayUpdateChannel")
    #expect(delegate.feed == nil)
    #expect(delegate.channel == .stable)
    #expect(delegate.allowed.isEmpty)
  }
}
