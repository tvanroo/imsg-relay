import PhotosRelayCore
import RelayCore
import SwiftUI

struct DestinationEditorSheet: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss

  private let existingDestination: DestinationConfig?
  private let destinationID: String
  private let keychainAccount: String

  @State private var name: String
  @State private var kind: DestinationKind
  @State private var enabled: Bool
  @State private var setAsPhotosPrimary: Bool

  // Immich state
  @State private var immichEndpoints: [NetworkShareEndpoint]
  @State private var immichDeviceID: String
  @State private var immichAPIKey: String = ""
  @State private var hasStoredSecret: Bool
  @State private var immichSyncAlbums: Bool
  @State private var immichSyncStacks: Bool
  @State private var immichSyncTags: Bool
  @State private var immichSyncPeopleAndFaces: Bool
  @State private var immichTwoWayImportNew: Bool
  @State private var immichTwoWayFavorites: Bool
  @State private var immichTwoWayAlbums: Bool
  @State private var immichTwoWayDatesAndLocations: Bool
  @State private var immichAllowSelfSignedTLS: Bool

  // SMB / NFS & Local Volume state
  @State private var rootPath: String
  @State private var shareEndpoints: [NetworkShareEndpoint]
  @State private var archiveSubpath: String
  @State private var autoMountEnabled: Bool
  @State private var requireNetworkFilesystem: Bool
  @State private var expectedVolumeUUID: String

  // Shared draft row for adding an endpoint (Immich or SMB/NFS)
  @State private var draftEndpointLabel: String = ""
  @State private var draftEndpointAddress: String = ""

  // Network discovery & smart endpoint probe state
  @State private var isScanningNetwork = false
  @State private var includeExtendedPorts = false
  @State private var discoveredServices: [DiscoveredService] = []
  @State private var scanSummaryNote: String?
  @State private var isProbingAddress = false
  @State private var probeResult: EndpointProbeResult?

  // S3 / Restic state
  @State private var s3Endpoint: String
  @State private var s3Bucket: String
  @State private var s3Region: String
  @State private var s3Prefix: String
  @State private var s3ForcePathStyle: Bool
  @State private var s3AccessKey: String = ""
  @State private var s3SecretKey: String = ""
  @State private var resticRepo: String
  @State private var resticBinaryPath: String
  @State private var resticPassword: String = ""

  // Live probe state
  @State private var isTesting = false
  @State private var testStatusMessage: String?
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

      if let msg = testStatusMessage {
        HStack(spacing: 8) {
          Image(
            systemName: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(testSucceeded ? .green : .red)
          Text(msg)
            .font(.caption)
            .foregroundStyle(testSucceeded ? Color.primary : Color.red)
            .textSelection(.enabled)
            .lineLimit(3)
          Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background((testSucceeded ? Color.green : Color.red).opacity(0.08))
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

  // MARK: - Kind Picker & General

  private var kindSelectorSection: some View {
    RelayCard(title: "Destination Type") {
      LazyVGrid(
        columns: [
          GridItem(.flexible(), spacing: 10),
          GridItem(.flexible(), spacing: 10),
        ],
        spacing: 10
      ) {
        ForEach(DestinationKind.allCases, id: \.self) { k in
          let selected = kind == k
          Button {
            kind = k
            testStatusMessage = nil
          } label: {
            HStack(spacing: 10) {
              RelayIconBadge(systemImage: k.systemImage, tint: k.tintColor, size: 30)
              VStack(alignment: .leading, spacing: 2) {
                Text(k.displayName)
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Text(k.shortTagline)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                  .lineLimit(2)
              }
              Spacer()
              if selected {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(k.tintColor)
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? k.tintColor.opacity(0.1) : Color.clear)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                  selected ? k.tintColor : Color(nsColor: .separatorColor).opacity(0.55),
                  lineWidth: selected ? 1.5 : 1)
            )
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private var generalSection: some View {
    RelayCard(title: "General") {
      RelayLabeledInput("Display Name") {
        TextField(
          "",
          text: $name,
          prompt: Text(kind == .immich ? "e.g. Home Immich Server" : "e.g. NAS Archive")
        )
      }
      HStack(spacing: 20) {
        Toggle("Destination Enabled", isOn: $enabled)
        Toggle("Use as Primary for Apple Photos", isOn: $setAsPhotosPrimary)
        Spacer()
      }
      .font(.callout)
    }
  }

  // MARK: - Immich Editor

  private var immichSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "Server Addresses & Failover",
        subtitle:
          "Supports custom ports (e.g. :3001, :8443), smart HTTP/HTTPS detection, and LAN + Tailscale failover."
      ) {
        HStack(spacing: 10) {
          Button {
            scanNetwork(serviceTypes: [.immich])
          } label: {
            HStack(spacing: 6) {
              if isScanningNetwork {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "dot.radiowaves.left.and.right")
              }
              Text(isScanningNetwork ? "Scanning Network…" : "Scan Network")
            }
          }
          .disabled(isScanningNetwork)

          Toggle("Extended Ports (3001, 8080, 8443)", isOn: $includeExtendedPorts)
            .font(.caption)
            .toggleStyle(.checkbox)

          Spacer()
        }

        discoveryResultsPanel(for: [.immich])

        orderedEndpointList(endpoints: $immichEndpoints, isImmich: true)
        addEndpointRow(
          labelPrompt: "Home LAN",
          addressPrompt: "192.0.2.10, 192.0.2.10:3001, or https://immich.example.com",
          isImmich: true
        )
      }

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

      RelayCard(
        title: "Apple Photos -> Immich Sync",
        subtitle: "Includes SHA-1 deduplication, Live Photos, and XMP sidecars."
      ) {
        LazyVGrid(
          columns: [GridItem(.flexible()), GridItem(.flexible())],
          alignment: .leading,
          spacing: 10
        ) {
          Toggle("Sync Albums", isOn: $immichSyncAlbums)
          Toggle("Stack RAW+JPEG & Edits", isOn: $immichSyncStacks)
          Toggle("Keywords -> Tags", isOn: $immichSyncTags)
          Toggle("Apple People & Faces (IoU)", isOn: $immichSyncPeopleAndFaces)
        }
        .font(.callout)

        Divider().padding(.vertical, 2)

        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Opt-In Two-Way Sync (Immich -> Apple Photos)")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer()
            RelayPill(text: "Non-Destructive", tint: .teal)
          }
          LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            alignment: .leading,
            spacing: 10
          ) {
            Toggle("Import New Uploads", isOn: $immichTwoWayImportNew)
            Toggle("Two-Way Favorites", isOn: $immichTwoWayFavorites)
            Toggle("Two-Way Albums", isOn: $immichTwoWayAlbums)
            Toggle("Two-Way Dates & GPS", isOn: $immichTwoWayDatesAndLocations)
          }
          .font(.callout)
        }
      }
    }
  }

  // MARK: - Network Share (SMB / NFS)

  private var networkShareSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(
        title: "Failover Share URLs",
        subtitle: "Auto-mounts via NetFS without sudo and stays sticky until disconnected."
      ) {
        HStack {
          Button {
            scanNetwork(serviceTypes: [.smbShare, .nfsShare])
          } label: {
            HStack(spacing: 6) {
              if isScanningNetwork {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "dot.radiowaves.left.and.right")
              }
              Text(isScanningNetwork ? "Scanning Network…" : "Scan Network (SMB / NFS)")
            }
          }
          .disabled(isScanningNetwork)
          Spacer()
        }

        discoveryResultsPanel(for: [.smbShare, .nfsShare])

        orderedEndpointList(endpoints: $shareEndpoints, isImmich: false)
        addEndpointRow(
          labelPrompt: "Home LAN",
          addressPrompt: "nfs://192.0.2.10/export/shared or smb://nas.local/photos",
          isImmich: false
        )
        RelayLabeledInput("Archive Subfolder inside Share") {
          TextField("", text: $archiveSubpath, prompt: Text("mac-relay-archive"))
        }
        HStack(spacing: 18) {
          Toggle("Auto-mount & failover via NetFS", isOn: $autoMountEnabled)
          Toggle("Block unmounted /Volumes stubs", isOn: $requireNetworkFilesystem)
        }
        .font(.callout)
      }

      RelayCard(
        title: "Manual Mount Fallback (Optional)",
        subtitle: "Used only when no failover share URLs are listed above."
      ) {
        RelayLabeledInput("Mounted Folder Path") {
          TextField("", text: $rootPath, prompt: Text("/Volumes/PhotosArchive"))
        }
      }
    }
  }

  // MARK: - Local Volume / S3 / Restic

  private var localVolumeSection: some View {
    RelayCard(title: "Local / External Volume") {
      RelayLabeledInput("Root Folder Path") {
        TextField("", text: $rootPath, prompt: Text("/Volumes/BackupDrive/Photos"))
      }
      HStack(alignment: .bottom, spacing: 8) {
        RelayLabeledInput("Expected Volume UUID") {
          TextField("", text: $expectedVolumeUUID, prompt: Text("Detected macOS APFS UUID"))
        }
        Button("Detect UUID") {
          if let detected = vm.detectVolumeUUID(forPath: rootPath) {
            expectedVolumeUUID = detected
          }
        }
        .disabled(rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
  }

  private var s3Section: some View {
    VStack(alignment: .leading, spacing: 14) {
      RelayCard(title: "S3 / Backblaze B2 / Cloudflare R2 Endpoint") {
        HStack {
          Button {
            scanNetwork(serviceTypes: [.s3Compatible])
          } label: {
            HStack(spacing: 6) {
              if isScanningNetwork {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "dot.radiowaves.left.and.right")
              }
              Text(isScanningNetwork ? "Scanning Network…" : "Scan Local MinIO")
            }
          }
          .disabled(isScanningNetwork)
          Spacer()
        }

        discoveryResultsPanel(for: [.s3Compatible])

        RelayLabeledInput("Endpoint URL") {
          TextField("", text: $s3Endpoint, prompt: Text("https://s3.us-west-004.backblazeb2.com"))
        }
        HStack(spacing: 10) {
          RelayLabeledInput("Bucket") {
            TextField("", text: $s3Bucket, prompt: Text("my-photo-archive"))
          }
          RelayLabeledInput("Region") {
            TextField("", text: $s3Region, prompt: Text("us-east-1"))
          }
          RelayLabeledInput("Prefix") {
            TextField("", text: $s3Prefix, prompt: Text("mac-relay"))
          }
        }
        Toggle("Use Path-Style Requests", isOn: $s3ForcePathStyle)
          .font(.callout)
      }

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

  // MARK: - Ordered Endpoints Helper Views

  private func orderedEndpointList(
    endpoints: Binding<[NetworkShareEndpoint]>,
    isImmich: Bool
  ) -> some View {
    Group {
      if endpoints.wrappedValue.isEmpty {
        Text(
          isImmich
            ? "No server URLs added yet. Add your LAN or Tailscale Immich address below."
            : "No failover share URLs added yet."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      } else {
        VStack(spacing: 6) {
          ForEach(Array(endpoints.wrappedValue.enumerated()), id: \.element.id) { idx, ep in
            HStack(spacing: 8) {
              Text("#\(idx + 1)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22)
              RelayPill(text: ep.label, tint: isImmich ? .blue : .indigo)
              Text(ep.shareURL)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
              Spacer()
              Button {
                guard idx > 0 else { return }
                endpoints.wrappedValue.swapAt(idx, idx - 1)
              } label: {
                Image(systemName: "arrow.up")
              }
              .buttonStyle(.borderless)
              .disabled(idx == 0)

              Button {
                guard idx + 1 < endpoints.wrappedValue.count else { return }
                endpoints.wrappedValue.swapAt(idx, idx + 1)
              } label: {
                Image(systemName: "arrow.down")
              }
              .buttonStyle(.borderless)
              .disabled(idx + 1 >= endpoints.wrappedValue.count)

              Button(role: .destructive) {
                endpoints.wrappedValue.removeAll { $0.id == ep.id }
              } label: {
                Image(systemName: "trash")
              }
              .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.65))
            )
          }
        }
      }
    }
  }

  private func addEndpointRow(
    labelPrompt: String,
    addressPrompt: String,
    isImmich: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .bottom, spacing: 8) {
        RelayLabeledInput("Label") {
          TextField("", text: $draftEndpointLabel, prompt: Text(labelPrompt))
        }
        .frame(width: 120)

        RelayLabeledInput(isImmich ? "Server IP, Host:Port, or URL" : "Share URL") {
          TextField("", text: $draftEndpointAddress, prompt: Text(addressPrompt))
            .onChange(of: draftEndpointAddress) { _, _ in
              probeResult = nil
            }
        }

        if isImmich {
          Button {
            probeAndAddImmichEndpoint()
          } label: {
            HStack(spacing: 5) {
              if isProbingAddress {
                ProgressView().controlSize(.small)
              }
              Text(isProbingAddress ? "Checking…" : "Check & Add")
            }
          }
          .buttonStyle(.borderedProminent)
          .disabled(
            isProbingAddress
              || draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          )
        }

        Button("Add") {
          commitDraftEndpoint(isImmich: isImmich)
        }
        .disabled(draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      if isImmich {
        let preview = ImmichDestination.normalizeServerURL(draftEndpointAddress)
        if !preview.isEmpty
          && preview != draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        {
          Text("Default URL: \(preview) (use 'Check & Add' to auto-probe HTTP/HTTPS)")
            .font(.caption2.monospaced())
            .foregroundStyle(.blue)
        }

        if let res = probeResult {
          probeFeedbackBanner(res)
        }
      }
    }
  }

  @ViewBuilder
  private func discoveryResultsPanel(for types: Set<DiscoveredServiceType>) -> some View {
    let filtered = discoveredServices.filter { types.contains($0.serviceType) }
    if let note = scanSummaryNote {
      Text(note)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    if !filtered.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(filtered) { svc in
          let alreadyAdded: Bool = {
            switch svc.serviceType {
            case .immich:
              return immichEndpoints.contains {
                $0.shareURL.caseInsensitiveCompare(svc.canonicalURL) == .orderedSame
              }
            case .smbShare, .nfsShare:
              return shareEndpoints.contains {
                $0.shareURL.caseInsensitiveCompare(svc.canonicalURL) == .orderedSame
              }
            case .s3Compatible:
              return s3Endpoint.caseInsensitiveCompare(svc.canonicalURL) == .orderedSame
            }
          }()

          HStack(spacing: 8) {
            RelayPill(
              text: svc.origin.badgeText,
              tint: svc.origin == .tailscale ? .teal : .blue
            )
            if let ver = svc.version {
              RelayPill(text: ver, tint: .green)
            } else if svc.metadata["selfSignedTLS"] == "true" {
              RelayPill(text: "Self-Signed TLS", tint: .orange)
            } else {
              RelayPill(text: svc.serviceType.shortTag, tint: .secondary)
            }
            Text(svc.canonicalURL)
              .font(.caption.monospaced())
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
            Spacer()
            if alreadyAdded {
              Label("Added", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
            } else {
              Button(svc.serviceType == .s3Compatible ? "Use" : "+ Add") {
                applyDiscoveredService(svc)
              }
              .controlSize(.small)
              .buttonStyle(.borderedProminent)
            }
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.accentColor.opacity(0.08))
          )
        }
      }
    }
  }

  @ViewBuilder
  private func probeFeedbackBanner(_ res: EndpointProbeResult) -> some View {
    let tint: Color =
      switch res.status {
      case .verified: .green
      case .suggestedAlternative, .selfSignedTLS: .orange
      case .unreachable: .red
      }
    HStack(spacing: 8) {
      Image(
        systemName: res.status == .verified
          ? "checkmark.circle.fill"
          : (res.status == .unreachable
            ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
      )
      .foregroundStyle(tint)

      Text(res.detail)
        .font(.caption)
        .foregroundStyle(res.status == .unreachable ? Color.red : Color.primary)
        .textSelection(.enabled)

      Spacer()

      if res.status == .suggestedAlternative, let altURL = res.resolvedURL {
        Button("Use \(altURL)") {
          appendImmichEndpoint(url: altURL, labelHint: nil)
          probeResult = EndpointProbeResult(
            status: .verified,
            input: res.input,
            resolvedURL: altURL,
            immichVersion: res.immichVersion,
            detail: "Added \(altURL)"
          )
        }
        .controlSize(.small)
        .buttonStyle(.borderedProminent)
      } else if res.status == .selfSignedTLS, let tlsURL = res.resolvedURL {
        Button("Allow Self-Signed & Use") {
          immichAllowSelfSignedTLS = true
          appendImmichEndpoint(url: tlsURL, labelHint: nil)
          probeResult = EndpointProbeResult(
            status: .verified,
            input: res.input,
            resolvedURL: tlsURL,
            detail: "Enabled self-signed TLS and added \(tlsURL)"
          )
        }
        .controlSize(.small)
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(8)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(tint.opacity(0.09))
    )
  }

  private func scanNetwork(serviceTypes: Set<DiscoveredServiceType>) {
    isScanningNetwork = true
    scanSummaryNote = "Scanning local LAN, Bonjour, and Tailscale peers…"
    let allowSSL = immichAllowSelfSignedTLS
    let ext = includeExtendedPorts
    Task {
      let res = await vm.scanNetworkForServices(
        serviceTypes: serviceTypes,
        includeExtendedPorts: ext,
        allowSelfSignedTLS: allowSSL
      )
      isScanningNetwork = false
      discoveredServices = res.services
      let elapsed = String(format: "%.1fs", res.durationSeconds)
      scanSummaryNote =
        res.services.isEmpty
        ? "Scan finished in \(elapsed) (LAN hosts=\(res.scannedLANHosts), Tailscale peers=\(res.scannedTailscalePeers)) — no matching services found."
        : "Found \(res.services.count) service(s) in \(elapsed) (LAN hosts=\(res.scannedLANHosts), Tailscale peers=\(res.scannedTailscalePeers))."
    }
  }

  private func probeAndAddImmichEndpoint() {
    let raw = draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return }
    isProbingAddress = true
    probeResult = nil
    let allowSSL = immichAllowSelfSignedTLS
    Task {
      let res = await vm.probeImmichEndpoint(raw, allowSelfSignedTLS: allowSSL)
      isProbingAddress = false
      probeResult = res
      if res.status == .verified, let verifiedURL = res.resolvedURL {
        appendImmichEndpoint(url: verifiedURL, labelHint: nil)
      }
    }
  }

  private func applyDiscoveredService(_ svc: DiscoveredService) {
    switch svc.serviceType {
    case .immich:
      if svc.metadata["selfSignedTLS"] == "true" {
        immichAllowSelfSignedTLS = true
      }
      appendImmichEndpoint(url: svc.canonicalURL, labelHint: svc.origin.badgeText)
      if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        name = "Immich (\(svc.suggestedLabel))"
      }
    case .smbShare, .nfsShare:
      if !shareEndpoints.contains(where: {
        $0.shareURL.caseInsensitiveCompare(svc.canonicalURL) == .orderedSame
      }) {
        shareEndpoints.append(
          NetworkShareEndpoint(label: svc.origin.badgeText, shareURL: svc.canonicalURL)
        )
      }
    case .s3Compatible:
      s3Endpoint = svc.canonicalURL
    }
  }

  private func appendImmichEndpoint(url: String, labelHint: String?) {
    let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanURL.isEmpty else { return }
    guard
      !immichEndpoints.contains(where: {
        $0.shareURL.caseInsensitiveCompare(cleanURL) == .orderedSame
      })
    else {
      draftEndpointLabel = ""
      draftEndpointAddress = ""
      return
    }
    let cleanLabel = draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackLabel =
      labelHint ?? inferredEndpointLabel(for: cleanURL, index: immichEndpoints.count)
    let finalLabel = cleanLabel.isEmpty ? fallbackLabel : cleanLabel
    immichEndpoints.append(NetworkShareEndpoint(label: finalLabel, shareURL: cleanURL))
    draftEndpointLabel = ""
    draftEndpointAddress = ""
  }

  private func inferredEndpointLabel(for urlString: String, index: Int) -> String {
    guard let host = URL(string: urlString)?.host else {
      return "Server \(index + 1)"
    }
    if host.hasPrefix("100.") {
      let octets = host.split(separator: ".")
      if octets.count == 4, let second = Int(octets[1]), (64...127).contains(second) {
        return "Tailscale"
      }
    }
    if host.hasSuffix(".ts.net") {
      return "Tailscale"
    }
    if ImmichEndpointProbe.isIPv4Literal(host) || host.hasSuffix(".local") || host == "localhost" {
      return "LAN"
    }
    return "Public"
  }

  private func commitDraftEndpoint(isImmich: Bool) {
    let raw = draftEndpointAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return }
    let resolvedURL = isImmich ? ImmichDestination.normalizeServerURL(raw) : raw
    guard !resolvedURL.isEmpty else { return }

    let targetList = isImmich ? immichEndpoints : shareEndpoints
    let cleanLabel = draftEndpointLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    let lbl =
      cleanLabel.isEmpty
      ? (isImmich
        ? inferredEndpointLabel(for: resolvedURL, index: targetList.count)
        : "Endpoint \(targetList.count + 1)")
      : cleanLabel
    let ep = NetworkShareEndpoint(label: lbl, shareURL: resolvedURL)
    if isImmich {
      immichEndpoints.append(ep)
    } else {
      shareEndpoints.append(ep)
    }
    draftEndpointLabel = ""
    draftEndpointAddress = ""
  }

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

  private var canSave: Bool {
    !vm.isRunningPhotosTask && !vm.isRunningAdditionalSources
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
