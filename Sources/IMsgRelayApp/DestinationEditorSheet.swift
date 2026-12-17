import PhotosRelayCore
import RelayCore
import SwiftUI

struct DestinationEditorSheet: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss

  private let existingDestination: DestinationConfig?
  private let destinationID: String
  private let keychainAccount: String

  @State var name: String
  @State var kind: DestinationKind
  @State var enabled: Bool
  @State var setAsPhotosPrimary: Bool

  // Immich state
  @State var immichEndpoints: [NetworkShareEndpoint]
  @State private var immichDeviceID: String
  @State private var immichAPIKey: String = ""
  @State private var hasStoredSecret: Bool
  @State var immichSyncAlbums: Bool
  @State var immichSyncStacks: Bool
  @State var immichSyncTags: Bool
  @State var immichSyncPeopleAndFaces: Bool
  @State var immichTwoWayImportNew: Bool
  @State var immichTwoWayFavorites: Bool
  @State var immichTwoWayAlbums: Bool
  @State var immichTwoWayDatesAndLocations: Bool
  @State var immichAllowSelfSignedTLS: Bool

  // SMB / NFS & Local Volume state
  @State var rootPath: String
  @State var shareEndpoints: [NetworkShareEndpoint]
  @State var archiveSubpath: String
  @State var autoMountEnabled: Bool
  @State var requireNetworkFilesystem: Bool
  @State var expectedVolumeUUID: String

  // Shared draft row for adding an endpoint (Immich or SMB/NFS)
  @State var draftEndpointLabel: String = ""
  @State var draftEndpointAddress: String = ""

  // Network discovery & smart endpoint probe state
  @State var isScanningNetwork = false
  @State var includeExtendedPorts = false
  @State var discoveredServices: [DiscoveredService] = []
  @State var scanSummaryNote: String?
  @State var isProbingAddress = false
  @State var probeResult: EndpointProbeResult?

  // S3 / Restic state
  @State var s3Endpoint: String
  @State var s3Bucket: String
  @State var s3Region: String
  @State var s3Prefix: String
  @State var s3ForcePathStyle: Bool
  @State private var s3AccessKey: String = ""
  @State private var s3SecretKey: String = ""
  @State private var resticRepo: String
  @State private var resticBinaryPath: String
  @State private var resticPassword: String = ""

  // Live probe state
  @State private var isTesting = false
  @State var testStatusMessage: String?
  @State private var testSucceeded = false

  init(vm: RelayViewModel, existing: DestinationConfig?, prefill: DiscoveredService? = nil) {
    self.vm = vm
    self.existingDestination = existing
    let resolvedID = existing?.id ?? UUID().uuidString.lowercased()
    self.destinationID = resolvedID
    let resolvedAccount = existing?.keychainAccount ?? resolvedID
    self.keychainAccount = resolvedAccount

    let initialKind = existing?.kind ?? prefill?.serviceType.defaultDestinationKind ?? .immich
    let initialName: String =
      if let existing {
        existing.name
      } else if let prefill {
        prefill.serviceType == .immich
          ? "Immich (\(prefill.suggestedLabel))"
          : prefill.displayName
      } else {
        ""
      }

    _name = State(initialValue: initialName)
    _kind = State(initialValue: initialKind)
    _enabled = State(initialValue: existing?.enabled ?? true)
    let isCurrentlyPrimary =
      existing.map { vm.multiConfig.photos.primaryDestinationID == $0.id }
      ?? (vm.multiConfig.photos.primaryDestinationID == nil)
    _setAsPhotosPrimary = State(initialValue: isCurrentlyPrimary)

    let prefillImmich: [NetworkShareEndpoint] =
      if existing == nil, let prefill, prefill.serviceType == .immich {
        [NetworkShareEndpoint(label: prefill.origin.badgeText, shareURL: prefill.canonicalURL)]
      } else {
        existing?.immichEndpoints ?? []
      }
    _immichEndpoints = State(initialValue: prefillImmich)
    _immichDeviceID = State(initialValue: existing?.immichDeviceID ?? "mac-relay")
    _hasStoredSecret = State(
      initialValue: existing != nil && vm.hasDestinationSecret(account: resolvedAccount))
    _immichSyncAlbums = State(initialValue: existing?.immichSyncAlbums ?? true)
    _immichSyncStacks = State(initialValue: existing?.immichSyncStacks ?? true)
    _immichSyncTags = State(initialValue: existing?.immichSyncTags ?? true)
    _immichSyncPeopleAndFaces = State(initialValue: existing?.immichSyncPeopleAndFaces ?? true)
    _immichTwoWayImportNew = State(initialValue: existing?.immichTwoWayImportNewAssets ?? false)
    _immichTwoWayFavorites = State(initialValue: existing?.immichTwoWayFavorites ?? false)
    _immichTwoWayAlbums = State(initialValue: existing?.immichTwoWayAlbums ?? false)
    _immichTwoWayDatesAndLocations = State(
      initialValue: existing?.immichTwoWayDatesAndLocations ?? false)
    _immichAllowSelfSignedTLS = State(
      initialValue: existing?.immichAllowSelfSignedTLS
        ?? (prefill?.metadata["selfSignedTLS"] == "true")
    )

    _rootPath = State(initialValue: existing?.rootPath ?? "")
    let prefillShares: [NetworkShareEndpoint] =
      if existing == nil, let prefill,
        prefill.serviceType == .smbShare || prefill.serviceType == .nfsShare
      {
        [NetworkShareEndpoint(label: prefill.origin.badgeText, shareURL: prefill.canonicalURL)]
      } else {
        existing?.shareEndpoints ?? []
      }
    _shareEndpoints = State(initialValue: prefillShares)
    _archiveSubpath = State(
      initialValue: existing?.archiveSubpath.isEmpty == false
        ? existing!.archiveSubpath : "mac-relay-archive")
    _autoMountEnabled = State(initialValue: existing?.autoMountEnabled ?? true)
    _requireNetworkFilesystem = State(initialValue: existing?.requireNetworkFilesystem ?? true)
    _expectedVolumeUUID = State(initialValue: existing?.expectedVolumeUUID ?? "")

    let prefillS3 =
      if existing == nil, let prefill, prefill.serviceType == .s3Compatible {
        prefill.canonicalURL
      } else {
        existing?.s3Endpoint ?? ""
      }
    _s3Endpoint = State(initialValue: prefillS3)
    _s3Bucket = State(initialValue: existing?.s3Bucket ?? "")
    _s3Region = State(initialValue: existing?.s3Region ?? "us-east-1")
    _s3Prefix = State(initialValue: existing?.s3Prefix ?? "mac-relay")
    _s3ForcePathStyle = State(initialValue: existing?.s3ForcePathStyle ?? true)
    _resticRepo = State(initialValue: existing?.resticRepo ?? "")
    _resticBinaryPath = State(
      initialValue: existing?.resticBinaryPath ?? "/opt/homebrew/bin/restic")
  }

  private var isEditing: Bool { existingDestination != nil }

  var body: some View {
    VStack(spacing: 0) {
      sheetHeader
      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if !isEditing {
            kindSelectorSection
          }

          generalSection

          switch kind {
          case .immich:
            immichSection
          case .smbNAS:
            networkShareSection
          case .localVolume:
            localVolumeSection
          case .s3Compatible:
            s3Section
          case .restic:
            resticSection
          }
        }
        .padding(20)
      }
      .background(Color(nsColor: .windowBackgroundColor))

      if let shared = vm.multiConfig.assistantImmichDestination, shared.id == destinationID,
        !immichAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || !shared.isSameAssistantLibrary(as: buildDraftConfig(absorbingPendingEndpoint: true))
      {
        Text(
          "Saving stops assistant access to this library. Choose “Use as assistant library” to share it again."
        )
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
      }

      if transferActive {
        Text("You can save when the current transfer finishes.")
          .font(.callout).foregroundStyle(.secondary)
          .padding(.horizontal, 20).padding(.vertical, 6)
      }

      if let msg = testStatusMessage {
        DestinationTestResult(msg: msg, testSucceeded: testSucceeded)
      }

      Divider()
      sheetFooter
    }
    .frame(width: 620, height: 660)
  }

  // MARK: - Header & Footer

  private var sheetHeader: some View {
    HStack(spacing: 12) {
      RelayIconBadge(systemImage: kind.systemImage, tint: kind.tintColor, size: 38)
      VStack(alignment: .leading, spacing: 2) {
        Text(isEditing ? "Edit Destination" : "Add Destination")
          .font(.headline)
        Text(kind.shortTagline)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      RelayPill(text: kind.displayName, tint: kind.tintColor)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  private var sheetFooter: some View {
    HStack(spacing: 10) {
      Button("Cancel") { dismiss() }
        .keyboardShortcut(.cancelAction)

      Spacer()

      Button {
        runLiveTest()
      } label: {
        HStack(spacing: 6) {
          if isTesting {
            ProgressView().controlSize(.small)
          }
          Text(isTesting ? "Testing…" : "Test Connection")
        }
      }
      .disabled(isTesting || !canBuildDraft)

      Button(isEditing ? "Save Changes" : "Add Destination") {
        saveDestination()
      }
      .buttonStyle(.borderedProminent)
      .disabled(!canSave)
      .keyboardShortcut(.defaultAction)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }
}

extension DestinationEditorSheet {
  var immichCredentialsSection: some View {
    RelayCard(
      title: "Credentials & Device Identity",
      subtitle: "Stored encrypted in macOS Keychain (com.mac-relay.destinations)."
    ) {
      HStack {
        Text("API Key Status")
          .font(.caption.weight(.medium))
          .foregroundStyle(.secondary)
        Spacer()
        if hasStoredSecret {
          RelayPill(text: "Saved in Keychain", tint: .green, systemImage: "lock.fill")
        } else {
          RelayPill(text: "Not Set", tint: .orange, systemImage: "key")
        }
      }
      RelayLabeledInput(
        hasStoredSecret
          ? "Replace Immich API Key (leave blank to keep existing)" : "Immich API Key"
      ) {
        SecureField("", text: $immichAPIKey, prompt: Text("Paste Immich user API key"))
      }
      RelayLabeledInput("Device ID (for Immich deduplication)") {
        TextField("", text: $immichDeviceID, prompt: Text("mac-relay"))
      }
      Toggle(
        "Allow Self-Signed HTTPS Certificates (LAN / Tailscale)",
        isOn: $immichAllowSelfSignedTLS
      )
      .font(.callout)
    }
  }

  var s3CredentialsSection: some View {
    RelayCard(title: "Keychain Credentials") {
      HStack {
        Text("Secret Status").font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Spacer()
        RelayPill(
          text: hasStoredSecret ? "Saved in Keychain" : "Not Set",
          tint: hasStoredSecret ? .green : .orange,
          systemImage: hasStoredSecret ? "lock.fill" : "key"
        )
      }
      RelayLabeledInput("Access Key ID") {
        TextField("", text: $s3AccessKey, prompt: Text("AKIA..."))
      }
      RelayLabeledInput("Secret Access Key") {
        SecureField("", text: $s3SecretKey, prompt: Text("Leave blank to keep existing"))
      }
    }
  }

  private var resticSection: some View {
    RelayCard(title: "Restic Repository") {
      RelayLabeledInput("Repository Location") {
        TextField("", text: $resticRepo, prompt: Text("s3:https://... or /Volumes/Backup/restic"))
      }
      RelayLabeledInput("Restic Binary Path") {
        TextField("", text: $resticBinaryPath, prompt: Text("/opt/homebrew/bin/restic"))
      }
      RelayLabeledInput("Repository Password (Keychain)") {
        SecureField("", text: $resticPassword, prompt: Text("Leave blank to keep existing"))
      }
    }
  }
}

extension DestinationEditorSheet {
  // MARK: - Build Draft & Actions

  private var canBuildDraft: Bool {
    switch kind {
    case .immich:
      return !immichEndpoints.isEmpty
        || !draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .smbNAS:
      return !shareEndpoints.isEmpty
        || !draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .localVolume:
      return !rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .s3Compatible:
      return !s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .restic:
      return !resticRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  private var transferActive: Bool {
    vm.isRunningPhotosTask || vm.livePhotoTransfers > 0 || vm.isRunningAdditionalSources
  }

  private var canSave: Bool {
    !transferActive
      && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && canBuildDraft
  }

  private func buildDraftConfig(absorbingPendingEndpoint: Bool) -> DestinationConfig {
    var effectiveImmich = immichEndpoints
    var effectiveShares = shareEndpoints

    let pendingRaw = draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    if absorbingPendingEndpoint && !pendingRaw.isEmpty {
      let lbl =
        draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? (kind == .immich
          ? "Server \(effectiveImmich.count + 1)" : "Endpoint \(effectiveShares.count + 1)")
        : draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines)
      if kind == .immich {
        effectiveImmich.append(
          NetworkShareEndpoint(
            label: lbl, shareURL: ImmichDestination.normalizeServerURL(pendingRaw))
        )
      } else if kind == .smbNAS {
        effectiveShares.append(NetworkShareEndpoint(label: lbl, shareURL: pendingRaw))
      }
    }

    // Also normalize any pre-existing Immich URLs on save
    effectiveImmich = effectiveImmich.map {
      NetworkShareEndpoint(
        id: $0.id,
        label: $0.label,
        shareURL: ImmichDestination.normalizeServerURL($0.shareURL),
        mountOptions: $0.mountOptions
      )
    }

    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return DestinationConfig(
      id: destinationID,
      name: cleanName.isEmpty ? "Untitled Destination" : cleanName,
      kind: kind,
      enabled: enabled,
      rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines),
      shareEndpoints: kind == .smbNAS ? effectiveShares : [],
      archiveSubpath: archiveSubpath.trimmingCharacters(in: .whitespacesAndNewlines),
      autoMountEnabled: autoMountEnabled,
      expectedVolumeUUID: expectedVolumeUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : expectedVolumeUUID.trimmingCharacters(in: .whitespacesAndNewlines),
      requireNetworkFilesystem: kind == .smbNAS ? requireNetworkFilesystem : false,
      immichEndpoints: kind == .immich ? effectiveImmich : [],
      immichDeviceID: immichDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "mac-relay" : immichDeviceID.trimmingCharacters(in: .whitespacesAndNewlines),
      immichSyncAlbums: immichSyncAlbums,
      immichSyncStacks: immichSyncStacks,
      immichSyncTags: immichSyncTags,
      immichSyncPeopleAndFaces: immichSyncPeopleAndFaces,
      immichTwoWayImportNewAssets: immichTwoWayImportNew,
      immichTwoWayFavorites: immichTwoWayFavorites,
      immichTwoWayAlbums: immichTwoWayAlbums,
      immichTwoWayDatesAndLocations: immichTwoWayDatesAndLocations,
      immichAllowSelfSignedTLS: immichAllowSelfSignedTLS,
      s3Endpoint: s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
      s3Bucket: s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines),
      s3Region: s3Region.trimmingCharacters(in: .whitespacesAndNewlines),
      s3Prefix: s3Prefix.trimmingCharacters(in: .whitespacesAndNewlines),
      s3ForcePathStyle: s3ForcePathStyle,
      resticRepo: resticRepo.trimmingCharacters(in: .whitespacesAndNewlines),
      resticBinaryPath: resticBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines),
      keychainAccount: keychainAccount
    )
  }

  private func runLiveTest() {
    isTesting = true
    testStatusMessage = nil
    let draft = buildDraftConfig(absorbingPendingEndpoint: true)
    let tKey = immichAPIKey
    let tS3AK = s3AccessKey
    let tS3SK = s3SecretKey
    let tResticPW = resticPassword
    Task {
      let res = await vm.testDraftDestination(
        draft,
        transientImmichAPIKey: tKey.isEmpty ? nil : tKey,
        transientS3AccessKey: tS3AK.isEmpty ? nil : tS3AK,
        transientS3SecretKey: tS3SK.isEmpty ? nil : tS3SK,
        transientResticPassword: tResticPW.isEmpty ? nil : tResticPW
      )
      isTesting = false
      switch res {
      case .success(let detail):
        testSucceeded = true
        testStatusMessage = "Connected: \(detail)"
      case .failure(let err):
        testSucceeded = false
        testStatusMessage = err.localizedDescription
      }
    }
  }

  private func saveDestination() {
    let draft = buildDraftConfig(absorbingPendingEndpoint: true)
    var savedSecretOK = true
    if kind == .immich && !immichAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      savedSecretOK = vm.saveImmichAPIKey(account: keychainAccount, apiKey: immichAPIKey)
    } else if kind == .s3Compatible
      && !s3AccessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      savedSecretOK = vm.saveS3Credentials(
        account: keychainAccount,
        accessKeyID: s3AccessKey.trimmingCharacters(in: .whitespacesAndNewlines),
        secretKey: s3SecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
      )
    } else if kind == .restic
      && !resticPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      savedSecretOK = vm.saveResticPassword(account: keychainAccount, password: resticPassword)
    }

    guard savedSecretOK else {
      testSucceeded = false
      testStatusMessage = vm.lastError ?? "Failed to save credentials to macOS Keychain."
      return
    }

    guard vm.upsertDestination(draft, makePhotosPrimary: setAsPhotosPrimary) else {
      testSucceeded = false
      testStatusMessage = vm.lastError ?? "Storage settings could not be saved."
      return
    }
    dismiss()
  }
}
