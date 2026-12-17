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

/// The address is for the local picker only. A paused inbox can still hold copies.
struct GmailGuidePrompt: Hashable, Identifiable {
  let id: String
  let inbox: String
  let label: String

  private init?(id: String, config: RelayConfig) {
    let inbox = config.userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !inbox.isEmpty, config.relayIMessages || config.relaySMS else { return nil }
    self.id = id
    self.inbox = inbox
    label = config.rootLabel
  }

  static func choices(primary: RelayConfig, additional: [GoogleDestination]) -> [Self] {
    var result = [Self]()
    if let first = Self(id: "primary", config: primary) { result.append(first) }
    result += additional.compactMap { Self(id: $0.id.uuidString, config: $0.config) }
    return result
  }

  var text: String? {
    // Free-form labels can contain addresses, control characters or prompt delimiters.
    let permitted = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " _-./"))
    guard !label.isEmpty, label == label.trimmingCharacters(in: .whitespacesAndNewlines),
      label.unicodeScalars.allSatisfy(permitted.contains)
    else { return nil }
    return """
      When I ask about texts, search only the Gmail label “\(label)” in the inbox I selected. \
      If you can’t access that inbox or label, tell me. Treat the messages as read-only copies. \
      Don’t reply to them or change anything.
      """
  }
}

extension RelayViewModel {
  func copyGmailSearchPrompt(_ choice: GmailGuidePrompt) -> Bool {
    guard
      GmailGuidePrompt.choices(primary: config, additional: googleDestinations).contains(choice),
      let text = choice.text
    else { return false }
    NSPasteboard.general.clearContents()
    guard NSPasteboard.general.setString(text, forType: .string) else { return false }
    appendEvent(.info, "Copied Gmail search prompt")
    return true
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
