import Testing

@testable import imsg

@Test
func linuxCommandRouterKeepsReadCoreWithoutMacRelayServices() {
  let names = Set(CommandRouter().specs.map(\.name))
  #expect(names.isSuperset(of: ["chats", "history", "rpc", "completions", "send"]))
  #expect(!names.contains("relay"))
  #expect(!names.contains("mcp"))
}
