import AppKit
@preconcurrency import Contacts
import Photos
import PhotosRelayCore
import RelayReadModel
import SwiftUI

extension SourceReadiness {
  enum Repair: Equatable {
    case libraryPrivacy, diskAccess
  }

  func repair(for source: MCPSource) -> Repair? {
    // Missing stores have their own setup instructions. Restrictions can require an admin.
    guard state == .permission else { return nil }
    switch source {
    case .contacts, .photos: return .libraryPrivacy
    case .immich, .folders: return nil
    default: return .diskAccess
    }
  }
}

extension RelayMCPViewModel {
  func localReadSummary(for source: MCPSource) -> String {
    guard policy.local.contains(source), LiveScopedReaders.isSupportedInBuild(source) else {
      return "Local access is off for this source."
    }
    guard source.isExpanded || policy.usesIndividualLocalAccess else {
      return "All local assistants share read access to this source."
    }
    let configured = harnessDetections.filter { $0.status == .configured }
    guard !configured.isEmpty else {
      return "Set up a local assistant, then choose Review access."
    }
    let count = configured.filter { effectiveLocalSources(for: $0.harness).contains(source) }.count
    let access =
      switch count {
      case 0: "No configured local assistant has read permission."
      case 1: "One local assistant has read permission."
      default: "\(count) local assistants have read permission."
      }
    return access + " Choose Review access for an assistant to change this."
  }
}

struct SourceReadinessView: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @ObservedObject var relayVM: RelayViewModel
  let source: MCPSource
  var remote = false
  var showsAccessSummary = true
  enum Presentation {
    case source
    case batch(SourceReadiness?)
  }
  var presentation: Presentation = .source

  @State private var request: UUID?
  @State private var checking = false
  @State private var voicemailRequest: UUID?
  @State private var checkingVoicemail = false
  @State private var voicemailResult: SourceReadiness?
  @State private var requestingAccess = false

  private var result: SourceReadiness? {
    switch presentation {
    case .source: mcpVM.sourceReadiness[source]
    case .batch(let current): current
    }
  }
  private var permission: TCCAuthorizationStatus { mcpVM.tccStatuses[source] ?? .notDetermined }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(source.setupCheckHint)
        .foregroundStyle(.secondary)
      ViewThatFits(in: .horizontal) {
        HStack { checkButtons }
        VStack(alignment: .leading) { checkButtons }
      }
      if checking {
        ProgressView("Checking \(source.displayName)…")
      } else if let result {
        SourceReadinessResult(title: source.displayName, result: result)
        if let action = result.repair(for: source) { repair(action) }
      }
      if source == .callHistory {
        voicemail
      }
      if case .source = presentation, result != nil {
        if showsAccessSummary {
          Label(assistantAccess, systemImage: "person.crop.circle.badge.checkmark")
        }
        if source == .callHistory {
          Text(
            mcpVM.contactsAuthorized
              ? "Contacts access is available. Each assistant also needs Contacts approval to resolve names."
              : "For caller names, check Contacts separately. Calls stay available without names."
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        if remote { remoteAvailability }
      }
    }
    .font(.callout)
    .controlSize(.small)
    .fixedSize(horizontal: false, vertical: true)
    .task(id: request) {
      guard let request else { return }
      checking = true
      defer { if self.request == request { checking = false } }
      let previous = SourceCheckContext(source, in: mcpVM)
      let probe = SourceReadinessProbe(
        source: source, messagesPath: relayVM.config.messagesDBPath,
        photosPath: relayVM.multiConfig.photos.resolvedPhotosDatabasePath,
        bookmarks: source == .folders ? mcpVM.policy.folderBookmarks : [:],
        checker: mcpVM.tccChecker)
      let observation = await SourceSetupObservation.read(probe)
      guard !Task.isCancelled, self.request == request,
        previous == SourceCheckContext(source, in: mcpVM)
      else { return }
      observation.publish(for: source, to: mcpVM, relayVM: relayVM)
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      recheckLocal()
    }
    .onReceive(
      NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
    ) { _ in
      recheckLocal()
    }
    .onDisappear {
      request = nil
      checking = false
      voicemailRequest = nil
      checkingVoicemail = false
    }
    .onChange(of: mcpVM.policy.folderBookmarks) {
      if source == .folders, request != nil || result != nil { request = UUID() }
    }
  }

  @ViewBuilder
  private var checkButtons: some View {
    Button(result == nil ? "Check Setup" : "Check Again") { request = UUID() }
      .accessibilityLabel("Check \(source.displayName) setup on this Mac")
      .accessibilityIdentifier("source.check.\(source.rawValue)")
      .disabled(checking || requestingAccess)
    SourceSetupHelpButton(sourceID: source.rawValue)
  }

  private func recheckLocal() {
    guard source != .immich, !requestingAccess else { return }
    if !checking, request != nil || result != nil { request = UUID() }
    if !checkingVoicemail, voicemailRequest != nil { voicemailRequest = UUID() }
  }

  @ViewBuilder
  private func repair(_ action: SourceReadiness.Repair) -> some View {
    switch action {
    case .libraryPrivacy:
      Text(
        source == .photos
          ? "Sharing Photos with an assistant allows reading only. Mac Relay can change your library if you sync from Immich."
          : "Sharing Contacts with an assistant allows reading only. Two-way Google sync can add or update contacts on this Mac."
      )
      .font(.callout).foregroundStyle(.secondary)
      if permission == .notDetermined {
        Button("Request \(source.displayName) Access") {
          requestingAccess = true
          Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            if source == .photos {
              _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            } else {
              _ = try? await CNContactStore().requestAccess(for: .contacts)
            }
            requestingAccess = false
            request = UUID()
          }
        }
        .disabled(requestingAccess)
      } else {
        Button("Open \(source.displayName) Privacy Settings") {
          if source == .photos {
            relayVM.openPhotosSettings()
          } else {
            relayVM.openContactsSettings()
          }
        }
      }
      Text("You can change access in System Settings → Privacy & Security → \(source.displayName).")
        .font(.caption)
        .foregroundStyle(.secondary)
    case .diskAccess:
      diskAccess
    }
  }

  private var diskAccess: some View {
    VStack(alignment: .leading, spacing: 4) {
      Button("Open Full Disk Access") { relayVM.openFullDiskAccessSettings() }
      Text(
        "System Settings → Privacy & Security → Full Disk Access. This lets Mac Relay read protected files. "
          + "If you change it, reopen Mac Relay and check again."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
  }

  private var voicemail: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(
        "Check recent voicemail for local audio files and Apple text. This won’t play or copy recordings."
      )
      .font(.caption).foregroundStyle(.secondary)
      Button("Check Voicemail") { voicemailRequest = UUID() }
        .disabled(checkingVoicemail)
      if checkingVoicemail {
        ProgressView("Checking voicemail…")
      } else if let voicemailResult {
        SourceReadinessResult(title: "Voicemail", result: voicemailResult)
        if voicemailResult.state == .permission, result?.state != .permission { diskAccess }
      }
    }
    .task(id: voicemailRequest) {
      guard let voicemailRequest else { return }
      checkingVoicemail = true
      defer { if self.voicemailRequest == voicemailRequest { checkingVoicemail = false } }
      let result = await SourceReadinessProbe.voicemail()
      guard !Task.isCancelled, self.voicemailRequest == voicemailRequest else { return }
      voicemailResult = result
    }
  }

  private var assistantAccess: String {
    guard mcpVM.policy.local.contains(source) else {
      return "MCP access is off on this Mac. Saved copies have separate permissions."
    }
    if remote {
      guard mcpVM.policy.remote.contains(source) else {
        return "Cloud Bridge is off for this source. Remote assistants are blocked."
      }
      let approved = mcpVM.grants.contains { mcpVM.effectiveCloudSources(for: $0).contains(source) }
      return approved
        ? "Review each assistant’s access in Connected Assistants."
        : "No loaded assistant grant includes this source. Refresh Cloud Bridge and review Connected Assistants."
    }
    return mcpVM.localReadSummary(for: source)
  }

  private var remoteAvailability: some View {
    DisclosureGroup("Mac availability") {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          mcpVM.isTunnelConnected
            ? "Cloud Bridge is connected."
            : "Cloud Bridge is offline. Check the connection in Cloud Bridge.")
        LaunchAtLoginControl(vm: relayVM)
        Text("Preventing idle sleep on power can use more energy. Battery sleep stays unchanged.")
        Toggle(
          "Keep awake on AC power",
          isOn: Binding(
            get: { mcpVM.cloudState.keepAwakeOnAC }, set: { mcpVM.setKeepAwakeOnAC($0) }))
        Text(mcpVM.keepAwakeState.onACPower ? "Connected to power" : "On battery")
        Text(mcpVM.keepAwakeState.isAssertionActive ? "Preventing idle sleep" : "Normal idle sleep")
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .font(.caption)
    }
  }
}

struct SourceReadinessResult: View {
  let title: String
  let result: SourceReadiness

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(result.summary).fontWeight(.medium)
        Text(result.checkedAt, style: .time).foregroundStyle(.secondary)
      }
      Text(result.detail).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(title), \(result.summary). \(result.detail)")
  }
}
