import AppKit
import CryptoKit
import RelayMCP
import SwiftUI

/// The connector can keep the resource path after setup. Its random reference
/// is neither the Mac's private polling receipt nor an exchange credential.
struct BrowserSetup: Equatable, Sendable {
  let endpoint: String
  let reference: String
  let expires: Date
  private let receipt: String?
  var address: String { endpoint + "/" + reference }
  var requiresActivation: Bool { receipt != nil }

  struct Response: Decodable {
    let reference: String?
    let receipt: String?
    let expires: TimeInterval?
    let requested: Bool?
  }

  init(endpoint: String, response: Response, pending: Bool, now: Date = Date()) throws {
    guard Self.supports(endpoint), let reference = response.reference,
      reference.wholeMatch(of: /[a-f0-9]{64}/) != nil, let expiry = response.expires,
      expiry > now.timeIntervalSince1970, expiry <= now.timeIntervalSince1970 + 660,
      pending == (response.receipt != nil)
    else { throw URLError(.badServerResponse) }
    if let receipt = response.receipt {
      guard receipt.wholeMatch(of: /[a-f0-9]{64}/) != nil,
        SHA256.hash(data: Data(receipt.utf8)).map({ String(format: "%02x", $0) }).joined()
          == reference
      else { throw URLError(.badServerResponse) }
    }
    self.endpoint = endpoint
    self.reference = reference
    self.expires = Date(timeIntervalSince1970: expiry)
    self.receipt = response.receipt
  }

  static func supports(_ endpoint: String) -> Bool {
    ["https://mcp.mac-relay.com/mcp", "https://staging-mcp.mac-relay.com/mcp"].contains(endpoint)
  }

  static func create(endpoint: String, request: CloudPairingRequest?) async throws -> Self {
    let body = request.map { ["pairCode": $0.pairCode] } ?? [:]
    let response = try await post(endpoint, body)
    return try Self(endpoint: endpoint, response: response, pending: request == nil)
  }

  func check(_ request: CloudPairingRequest? = nil) async throws -> Bool {
    guard let receipt, expires > Date() else { throw URLError(.timedOut) }
    var body = ["receipt": receipt]
    body["pairCode"] = request?.pairCode
    return try await Self.post(endpoint, body).requested == true
  }

  private static func post(_ endpoint: String, _ body: [String: String]) async throws -> Response {
    guard supports(endpoint),
      let url = URL(string: endpoint)?.deletingLastPathComponent()
        .appendingPathComponent("pair/setup")
    else { throw URLError(.badURL) }
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 9)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(body)
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    let session = URLSession(configuration: config, delegate: NoSetupRedirect(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (data, result) = try await session.data(for: request)
    guard (result as? HTTPURLResponse)?.statusCode == 200, data.count < 1024 else {
      throw URLError(.badServerResponse)
    }
    return try JSONDecoder().decode(Response.self, from: data)
  }
}

private final class NoSetupRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

@MainActor
final class SetupWatcher {
  private var task: Task<Void, Never>?
  private var panel: NSPanel?
  private(set) var link: BrowserSetup?
  private(set) var draft: DirectPairingDraft?

  func cancel() {
    task?.cancel()
    task = nil
    link = nil
    draft = nil
    panel?.close()
    panel = nil
  }

  func start(_ setup: BrowserSetup, model: RelayMCPViewModel, draft: DirectPairingDraft) {
    cancel()
    guard setup.requiresActivation else { return }
    link = setup
    self.draft = draft
    let origin = model.activeEndpointResolution.apiOrigin
    task = Task { [weak self, weak model] in
      var failures = 0
      while !Task.isCancelled && setup.expires > Date() {
        guard let model, !model.isTornDown, origin == model.activeEndpointResolution.apiOrigin,
          self?.link == setup
        else { break }
        if self?.panel == nil {
          do {
            let requested = try await setup.check()
            guard !Task.isCancelled, self?.link == setup,
              origin == model.activeEndpointResolution.apiOrigin,
              setup.expires > Date()
            else { break }
            if requested { self?.present(setup, model: model) }
            failures = 0
          } catch {
            failures += 1
            if failures >= 3 {
              if !Task.isCancelled && self?.link == setup {
                model.cloudErrorMessage =
                  "Setup stopped. Check your connection and copy a new MCP URL."
              }
              break
            }
          }
        }
        try? await Task.sleep(for: .seconds(6))
      }
      if self?.link == setup {
        if setup.expires <= Date(), !Task.isCancelled {
          model?.cloudErrorMessage = "Setup expired. Copy a new MCP URL and try again."
        }
        self?.cancel()
      }
    }
  }

  private func present(_ setup: BrowserSetup, model: RelayMCPViewModel) {
    let window = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 620, height: 510),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.hidesOnDeactivate = false
    window.title = "Mac Relay — Connect an assistant"
    window.contentMinSize = NSSize(width: 470, height: 330)
    window.contentView = NSHostingView(rootView: SetupActivation(model: model, setup: setup))
    panel = window
    window.center()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }
}

private struct SetupActivation: View {
  @ObservedObject var model: RelayMCPViewModel
  let setup: BrowserSetup
  @State private var continuing = false
  @State private var issue: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Your assistant is ready to connect").font(.title2.bold())
      Text(
        "Leave the browser open. You’ll review the request on this Mac before anything is shared.")
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if !model.isCloudDeviceBound {
            CloudGetStartedCard(mcpVM: model)
            CloudActivationCard(mcpVM: model)
          } else if !model.cloudPromptAvailability.isConnected {
            if !model.cloudState.cloudBridgeEnabled {
              Button("Turn on Cloud Bridge") { model.setCloudBridgeEnabled(true) }
            } else {
              Text("Waiting for Cloud Bridge…")
              Button("Reconnect") {
                Task {
                  await model.refreshCloudStatus()
                  await model.reconcileCloudTunnel()
                }
              }
            }
            Button("Manage account") { model.openManageAccount() }
          } else if let vm = model.setupRelayVM {
            CloudRemoteConsentCard(vm: vm, mcpVM: model)
          }
        }
      }
      if let problem = issue ?? model.cloudErrorMessage { Text(problem).foregroundStyle(.orange) }
      HStack {
        Button("Cancel") { model.setupWatcher.cancel() }.keyboardShortcut(.cancelAction)
        Spacer()
        if model.cloudPromptAvailability.isConnected {
          if model.policy.supportedRemoteSources.isEmpty { Text("Choose at least one source.") }
          Button("Continue pairing") { Task { await proceed() } }
            .buttonStyle(.borderedProminent)
            .disabled(
              continuing || model.isCloudBusy || model.cloudAccessSync.busy
                || model.policy.supportedRemoteSources.isEmpty)
        }
      }
    }.padding(20)
  }

  private func proceed() async {
    guard !continuing, model.setupWatcher.link == setup, setup.expires > Date() else { return }
    continuing = true
    defer { continuing = false }
    guard let draft = model.setupWatcher.draft,
      let code = await model.issuePairingCode(), model.setupWatcher.link == setup,
      model.activePairingRequest == code, setup.expires > Date()
    else {
      issue = "Couldn’t finish setup. Copy a new URL and try again."
      return
    }
    // Bind before the receipt exchange. The encrypted request can arrive before the HTTP reply.
    model.bindPairingDraft(draft, to: setup)
    guard (try? await setup.check(code)) == true else {
      issue = "Couldn’t finish setup. Copy a new URL and try again."
      return
    }
    if model.setupWatcher.link == setup { model.setupWatcher.cancel() }
  }
}

/// A browser rendezvous only. The Mac still signs its own request and the
/// existing source approval and browser confirmation remain mandatory.
enum AssistantDeviceCode {
  static func normalize(_ text: String) -> String? {
    let code = text.replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: " ", with: "").lowercased()
    return code.wholeMatch(of: /[a-f0-9]{12}/) != nil ? code : nil
  }

  static func link(_ url: URL) -> String? {
    let value = url.absoluteString
    let prefix =
      value.hasPrefix("mac-relay://claude/choose#")
      ? "mac-relay://claude/choose#" : "mac-relay://assistant/choose#"
    guard value.hasPrefix(prefix), let code = normalize(String(value.dropFirst(prefix.count))),
      value == prefix + code
    else { return nil }
    return code
  }
}

extension BrowserSetup {
  static func choose(endpoint: String, code: String, request: CloudPairingRequest? = nil)
    async throws
  {
    var body = ["deviceCode": code]
    body["pairCode"] = request?.pairCode
    guard try await post(endpoint, body).requested == true else {
      throw URLError(.badServerResponse)
    }
  }
}

extension RelayMCPViewModel {
  func chooseForAssistant(_ suggested: String?) {
    guard !choosingAssistant else { return }
    choosingAssistant = true
    func problem(_ text: String) {
      choosingAssistant = false
      let alert = NSAlert()
      alert.messageText = "Couldn’t connect the assistant"
      alert.informativeText = text
      alert.runModal()
    }
    let origin = activeEndpointResolution.apiOrigin
    guard cloudPromptAvailability.isConnected, !policy.supportedRemoteSources.isEmpty,
      let host = origin.host, ["api.mac-relay.com", "staging-api.mac-relay.com"].contains(host)
    else {
      problem("Connect Cloud Bridge and enable a source on this Mac first.")
      return
    }
    let endpoint =
      host == "api.mac-relay.com"
      ? "https://mcp.mac-relay.com/mcp" : "https://staging-mcp.mac-relay.com/mcp"
    let alert = NSAlert()
    alert.messageText = "Use this Mac with your assistant?"
    alert.informativeText =
      "Only continue if you started this connection. Match the code on mcp.mac-relay.com. Never use a code someone sent you."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
    field.placeholderString = "Code from the browser"
    field.font = .monospacedSystemFont(ofSize: 18, weight: .medium)
    if let suggested {
      field.stringValue = [
        suggested.prefix(4), suggested.dropFirst(4).prefix(4), suggested.suffix(4),
      ].joined(separator: " ").uppercased()
      field.isEditable = false
    }
    alert.accessoryView = field
    alert.addButton(withTitle: "Use this Mac")
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    alert.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else {
      choosingAssistant = false
      return
    }
    guard let code = AssistantDeviceCode.normalize(field.stringValue) else {
      problem("Enter all 12 characters shown in your browser.")
      return
    }
    let device = cloudState.deviceId
    Task { @MainActor in
      defer { choosingAssistant = false }
      do {
        try await BrowserSetup.choose(endpoint: endpoint, code: code)
        guard !isTornDown, device == cloudState.deviceId,
          origin == activeEndpointResolution.apiOrigin,
          incomingReview == nil, activePairingRequest == nil, setupWatcher.link == nil
        else {
          problem("Finish or cancel your current setup, then try again.")
          return
        }
        guard let request = await issuePairingCode() else { throw URLError(.cannotConnectToHost) }
        do {
          try await BrowserSetup.choose(endpoint: endpoint, code: code, request: request)
        } catch {
          if activePairingRequest == request && incomingReview == nil { clearPairingRequest() }
          throw error
        }
      } catch {
        problem(
          "Check that the code matches and the browser is still open. If it expired, choose Resume pairing in your browser."
        )
      }
    }
  }
}
