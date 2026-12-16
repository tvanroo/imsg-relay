import AdditionalSourcesCore
import Foundation
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import SwiftUI

#if os(macOS)
  import AppKit
  import Photos
#endif

extension RelayViewModel {
  var cloudAgentBootstrapPrompt: String {
    let label = config.rootLabel.isEmpty ? "iMessage" : config.rootLabel
    return
      "My selected conversations from Messages are archived read-only in my Gmail "
      + "under the `\(label)` label (plus `\(label)/Group` for group chats and "
      + "`\(label)/SMS` for SMS). Whenever I ask about my texts, messages, or "
      + "conversations with someone, search my Gmail using `label:\(label)` or "
      + "`from:email OR to:email` (phone-only contacts use `<digits>@imessage.local`, "
      + "and long threads roll over into `Part 2`, `Part 3`, etc. with a quoted "
      + "recap). Never attempt to reply to `@imessage.local` addresses — they are "
      + "read-only archives."
  }

  func copyCloudAgentPrompt() {
    #if os(macOS)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(cloudAgentBootstrapPrompt, forType: .string)
      appendEvent(.info, "Copied Cloud AI prompt to clipboard")
    #endif
  }

  func runLiveSmokeTest() {
    guard multiConfig.messagesGmailEnabled, primaryDeliveryConfig.enableContactEnrichmentSync,
      primaryDeliveryConfig.relayIMessages || primaryDeliveryConfig.relaySMS, isSignedIn,
      !isRunningSmokeTest
    else { return }
    isRunningSmokeTest = true
    smokeTestResult = nil
    lastError = nil
    let cid = config.oauthClientID
    let rootLabel = config.rootLabel
    let email = config.userEmail.isEmpty ? "me@imessage.local" : config.userEmail

    Task { [weak self] in
      guard let self else { return }
      defer { self.isRunningSmokeTest = false }
      do {
        let gmail = LiveGmailClient(oauth: self.oauth)
        let people = LivePeopleClient(oauth: self.oauth)

        let labels = try await gmail.ensureLabels(names: [rootLabel], clientID: cid)
        guard let labelID = labels[rootLabel] else {
          throw GmailClientError.invalidResponse
        }

        let runID = String(UUID().uuidString.prefix(8))
        let msg1ID = "<imsg.smoke1.\(runID)@imessage.local>"
        let msg2ID = "<imsg.smoke2.\(runID)@imessage.local>"
        let subject = "iMessage Relay Smoke Test (\(runID))"
        let now = EmailBuilder.rfc2822Date(Date())

        let mime1 = Data(
          """
          From: "iMsg Relay Test" <test@imessage.local>\r
          To: \(email)\r
          Subject: \(subject)\r
          Date: \(now)\r
          Message-ID: \(msg1ID)\r
          MIME-Version: 1.0\r
          Content-Type: text/plain; charset="UTF-8"\r
          \r
          Smoke test message 1 of 2 (thread start).\r
          """.utf8)
        let res1 = try await gmail.importMessage(
          rawMime: mime1, labelIDs: [labelID], threadID: nil, clientID: cid)

        let mime2 = Data(
          """
          From: \(email)\r
          To: "iMsg Relay Test" <test@imessage.local>\r
          Subject: \(subject)\r
          Date: \(now)\r
          Message-ID: \(msg2ID)\r
          In-Reply-To: \(msg1ID)\r
          References: \(msg1ID)\r
          MIME-Version: 1.0\r
          Content-Type: text/plain; charset="UTF-8"\r
          \r
          Smoke test message 2 of 2 (reply in same thread).\r
          """.utf8)
        let res2 = try await gmail.importMessage(
          rawMime: mime2, labelIDs: [labelID], threadID: res1.threadID, clientID: cid)

        let contacts = try await people.listConnections(clientID: cid)
        let passed = (res1.threadID == res2.threadID)
        let msg =
          passed
          ? "Passed: Gmail label '\(rootLabel)' OK, 2-message threading OK, People API OK (\(contacts.count) contacts)."
          : "Warning: Messages inserted but thread IDs differed."
        self.smokeTestResult = msg
        self.appendEvent(.info, "Smoke test: \(msg)")
      } catch {
        self.lastError = error.localizedDescription
        self.appendEvent(.error, "Smoke test failed: \(error.localizedDescription)")
      }
    }
  }

  func extractActivationURL(from errorText: String) -> URL? {
    let pattern = #"https://console\.(?:developers|cloud)\.google\.com/[^\s"\\]+"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
      let match = regex.firstMatch(
        in: errorText, range: NSRange(errorText.startIndex..<errorText.endIndex, in: errorText)),
      let range = Range(match.range, in: errorText)
    else { return nil }
    return URL(string: String(errorText[range]))
  }

  func refreshStatsOnly() async {
    if let rStore = try? RelayStore(), let snap = try? rStore.statsSnapshot() {
      stats = snap
    }
  }

  func loadRecentChats() async {
    let dbPath = config.messagesDBPath ?? MessageStore.defaultPath
    if let store = try? MessageStore(path: dbPath),
      let chats = try? store.listChats(limit: 40)
    {
      recentChats = chats
    }
  }
}
