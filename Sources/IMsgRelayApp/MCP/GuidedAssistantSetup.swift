import AppKit
import SwiftUI

enum SetupDestination: String, CaseIterable {
  case general = "General, Dot or ChatGPT"
  case gemini = "Gemini"
  case muse = "Muse"
  case grok = "Grok"

  var settings: URL? {
    switch self {
    case .gemini: URL(string: "https://gemini.google.com/devmode")
    case .grok: URL(string: "https://grok.com/connectors")
    case .general, .muse: nil
    }
  }

  static let check = "Use Mac Relay to call sources_list. Return only the count. Don’t open items."

  func payload(for setup: BrowserSetup, now: Date = Date()) -> String? {
    guard setup.expires > now else { return nil }
    switch self {
    case .general: return nil
    case .gemini, .grok: return setup.address
    case .muse:
      return """
        Use my existing Mac Relay connection if available. Otherwise create a Custom Connector \
        named Mac Relay using OAuth and show me Connect here. Use this full server URL only \
        in the connector. Don’t browse it or ask me for credentials.
        \(setup.address)
        Once connected, run this check. \(Self.check)
        """
    }
  }
}

struct GuidedAssistantSetup: View {
  let destination: SetupDestination
  let copied: Bool
  let preparing: Bool
  let copy: () -> Void
  @State private var checkStatus: String?
  @State private var showCheck = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Already connected? Skip setup and check your connection below.")
        .foregroundStyle(.secondary)
      Button {
        checkStatus = nil
        copy()
      } label: {
        Text(
          preparing
            ? "Preparing…" : destination == .muse ? "Copy Muse message" : "Copy server address")
      }
      .buttonStyle(.borderedProminent)
      .disabled(preparing)
      if copied && checkStatus == nil {
        ClipboardNotice(
          message: destination == .muse ? "Muse message copied" : "Server address copied")
      }
      if let settings = destination.settings {
        Link("Open \(destination.rawValue) settings ↗", destination: settings)
      }
      switch destination {
      case .gemini:
        Text(
          "Check your Google account. In Gemini Developer Mode, choose **Create new**. Paste into **MCP Server URL** and choose **Next**."
        )
        Text(
          "Leave additional settings blank. If Gemini says **already connected**, cancel and use **Check your connection** below."
        )
        .foregroundStyle(.secondary)
      case .grok:
        Text(
          "Choose **Add a custom connector** or **New Connector → Custom**. Paste the address. Choose **OAuth** if asked."
        )
        Text("On a team account, your administrator may need to enable this connector first.")
          .foregroundStyle(.secondary)
      case .muse:
        Text(
          "Paste the message into a private Muse chat. Choose **Connect** on the Mac Relay card, then **Connect** in the notice."
        )
      case .general: EmptyView()
      }
      if copied {
        Text("If the link expires, copy a fresh one here and reuse the same connector.")
          .foregroundStyle(.secondary)
      }
      Divider()
      Text(destination == .gemini ? "Choose what Gemini can read" : "Try one source first").font(
        .headline)
      Text(
        "Keep the browser open. Match the assistant address in both windows. Deny any unexpected request."
      )
      if destination == .gemini {
        Text(
          "Check the suggested name. Choose **Read only** and **Enable all**, or select individual sources. Remember the number selected."
        )
      } else {
        Text(
          "Check or enter a name. Choose **Read only**, then **Disable all**. Select one source you’re comfortable sharing."
        )
      }
      Text(
        "Choose **Approve access** on your Mac. Check your selection in the browser and choose **Connect**."
      )
      DisclosureGroup("Check your connection", isExpanded: $showCheck) {
        VStack(alignment: .leading, spacing: 8) {
          if destination == .gemini {
            Text(
              "In a new Gemini chat, type **@**, select **Mac Relay** or the name you gave the connector, then paste the test message."
            )
          } else {
            Text("Select Mac Relay in \(destination.rawValue) and send this message.")
          }
          Button("Copy test message") {
            let board = NSPasteboard.general
            let success = PairingClipboard.copy(
              SetupDestination.check, into: board, expected: board.changeCount,
              expires: Date().addingTimeInterval(600))
            checkStatus = success ? "Test message copied" : "Copy failed. Select the text below."
          }
          .disabled(preparing)
          if let checkStatus { Text(checkStatus).foregroundStyle(.secondary) }
          Text(SetupDestination.check).textSelection(.enabled)
            .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
          if destination == .gemini {
            Text(
              "The count should match your selection. If you approved 12 of 12, expect **12**. Check **AI Assistants** if you’re unsure."
            )
          } else {
            Text(
              "Expect **1** for one source. For an existing connection, count the enabled sources in **AI Assistants**."
            )
          }
          Text(
            "Wrong count? Check access in Mac Relay. Missing tool? Select the existing connector in a new chat."
          )
        }.padding(.top, 6)
      }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
  }
}

struct DotSetupFields: View {
  let copyServerURL: () -> Void
  let preparing: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let plugins = URL(string: "https://chatgpt.com/plugins") {
        Link("Open ChatGPT Plugins ↗", destination: plugins)
      }
      Text("Choose **Add (+) → Add custom MCP server**. Paste the full URL into **Server URL**.")
      Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
        GridRow {
          Text("Name").foregroundStyle(.secondary)
          Text("Mac Relay").textSelection(.enabled)
        }
        GridRow {
          Text("Server URL").foregroundStyle(.secondary)
          Button(preparing ? "Preparing…" : "Copy Server URL", action: copyServerURL)
            .disabled(preparing)
            .help("Paste this one-time address into the Server URL field in ChatGPT.")
        }
        GridRow {
          Text("Authentication").foregroundStyle(.secondary)
          Text("OAuth")
        }
      }
      Text(
        "Leave Description and Advanced OAuth settings blank. Read the warning and check the box if you agree."
      )
      Text(
        """
        Choose **Create as a plugin** → **Continue to Mac Relay**. \
        Approve access once on this Mac and choose **Connect** in the browser.
        """
      )
      Text("Back in the original chat, try this message.")
      Text("Use Mac Relay to call sources_list. Return only the count. Don’t open items.")
        .textSelection(.enabled)
        .padding(9)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
  }
}

struct AssistantGuideLink: View {
  let destination: SetupDestination

  var body: some View {
    let name = destination == .general ? "ChatGPT" : destination.rawValue
    if let url = URL(string: "https://mcp.mac-relay.com/docs/setup/" + name.lowercased()) {
      Link("Open the \(name) setup guide ↗", destination: url)
      Text(
        "Choose my Mac lets you pair without a private link. Use the options below for older connections."
      )
      .font(.callout).foregroundStyle(.secondary)
    }
  }
}
