import AdditionalSourcesCore
import IMsgCore
import IMsgRelayCore
import PhotosRelayCore
import RelayCore
import RelayReadModel
import SwiftUI

// MARK: - Destinations Manager View

private enum DestinationEditorMode: Identifiable {
  case add
  case addPrefilled(DiscoveredService)
  case edit(DestinationConfig)

  var id: String {
    switch self {
    case .add: return "add"
    case .addPrefilled(let svc): return "add-\(svc.id)"
    case .edit(let cfg): return "edit-\(cfg.id)"
    }
  }
}

struct DestinationsManagerView: View {
  @ObservedObject var vm: RelayViewModel
  var focusedID: String? = nil
  @State private var editorMode: DestinationEditorMode? = nil
  @State private var pendingDelete: DestinationConfig? = nil
  @State private var pendingLibrary: DestinationConfig?
  @State private var isScanningAllServices = false
  @State private var globalScanResult: DiscoveryScanResult? = nil

  var body: some View {
    RelayPageContainer {
      RelayPageHeader(
        title: "Destinations",
        subtitle:
          "Configure Immich servers, auto-mounted NFS/SMB shares, local APFS drives, S3/B2 buckets, and Restic repos."
      ) {
        HStack(spacing: 8) {
          Button {
            discoverAllServices()
          } label: {
            HStack(spacing: 6) {
              if isScanningAllServices {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "dot.radiowaves.left.and.right")
              }
              Text(isScanningAllServices ? "Discovering…" : "Discover Services")
            }
          }
          .disabled(isScanningAllServices)

          Button {
            editorMode = .add
          } label: {
            Label("Add Destination", systemImage: "plus")
          }
          .buttonStyle(.borderedProminent)
        }
      }

      if let scan = globalScanResult {
        discoveredServicesCard(scan)
      }

      if let focusedID, !vm.multiConfig.destinations.contains(where: { $0.id == focusedID }) {
        Text("This connection was removed.")
      } else if vm.multiConfig.destinations.isEmpty {
        RelayCard(
          title: "No Destinations Configured",
          subtitle:
            "Add an Immich Server (Direct API), NFS/SMB Share, External Drive, S3/B2 Bucket, or Restic Repo.",
          systemImage: "externaldrive.badge.plus",
          tint: .blue
        ) {
          Button("Add Your First Destination") {
            editorMode = .add
          }
          .buttonStyle(.borderedProminent)
        }
      } else {
        ForEach(vm.multiConfig.destinations.filter { focusedID == nil || $0.id == focusedID }) {
          dest in
          destinationCard(dest)
          if dest.kind == .immich {
            HStack {
              if vm.multiConfig.assistantLibrary == .immich(dest.id) {
                NavigationLink(
                  "Assistant permissions", value: EditorTarget(.source, MCPSource.immich.rawValue))
                Spacer()
                Button("Stop sharing this library") { vm.setAssistantLibrary(.disabled) }
              } else {
                Button("Use as assistant library…") { pendingLibrary = dest }
                  .disabled(!dest.enabled || dest.immichEndpoints.isEmpty)
              }
            }
          }
        }
      }
    }
    .sheet(item: $editorMode) { mode in
      switch mode {
      case .add:
        DestinationEditorSheet(vm: vm, existing: nil)
      case .addPrefilled(let svc):
        DestinationEditorSheet(vm: vm, existing: nil, prefill: svc)
      case .edit(let cfg):
        DestinationEditorSheet(vm: vm, existing: cfg)
      }
    }
    .alert(
      "Change the library assistants can read?",
      isPresented: Binding(
        get: { pendingLibrary != nil }, set: { if !$0 { pendingLibrary = nil } }),
      presenting: pendingLibrary
    ) { dest in
      Button("Use this library") { vm.setAssistantLibrary(.immich(dest.id), confirmed: dest) }
      Button("Cancel", role: .cancel) {}
    } message: { dest in
      Text(
        "All assistants with Immich permission will be able to read “"
          + vm.multiConfig.storageLabel(dest)
          + "” in place of the previous library. Photo backups stay the same.")
    }
    .alert(
      "Remove Destination?",
      isPresented: Binding(
        get: { pendingDelete != nil },
        set: { if !$0 { pendingDelete = nil } }
      ),
      presenting: pendingDelete
    ) { dest in
      Button("Remove", role: .destructive) {
        vm.deleteDestination(id: dest.id)
        pendingDelete = nil
      }
      Button("Cancel", role: .cancel) {
        pendingDelete = nil
      }
    } message: { dest in
      Text(
        "Remove “\(vm.multiConfig.storageLabel(dest))” from Mac Relay? Files already copied to this destination will stay there."
      )
    }
  }
}

extension DestinationsManagerView {
  private func discoveredServicesCard(_ scan: DiscoveryScanResult) -> some View {
    RelayCard(
      title: "Discovered Network Services",
      subtitle: String(
        format:
          "Scanned %d LAN hosts, %d Tailscale peers, %d Bonjour responders in %.1fs.",
        scan.scannedLANHosts,
        scan.scannedTailscalePeers,
        scan.bonjourCandidates,
        scan.durationSeconds
      ),
      systemImage: "dot.radiowaves.left.and.right",
      tint: .teal
    ) {
      if scan.services.isEmpty {
        HStack {
          Text("No Immich, SMB, NFS, or MinIO services detected on standard ports.")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Button("Dismiss") { globalScanResult = nil }
            .controlSize(.small)
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(scan.services) { svc in
            HStack(spacing: 10) {
              RelayIconBadge(
                systemImage: svc.serviceType.systemImageName,
                tint: svc.serviceType.defaultDestinationKind.tintColor,
                size: 28
              )
              RelayPill(text: svc.serviceType.shortTag, tint: .blue)
              RelayPill(
                text: svc.origin.badgeText,
                tint: svc.origin == .tailscale ? .teal : .secondary
              )
              if let ver = svc.version {
                RelayPill(text: ver, tint: .green)
              }
              Text(svc.canonicalURL)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
              Spacer()
              Button("Configure") {
                editorMode = .addPrefilled(svc)
              }
              .controlSize(.small)
              .buttonStyle(.borderedProminent)
            }
          }
          HStack {
            Spacer()
            Button("Clear Results") { globalScanResult = nil }
              .controlSize(.small)
          }
        }
      }
    }
  }

  private func discoverAllServices() {
    isScanningAllServices = true
    Task {
      let res = await vm.scanNetworkForServices(
        serviceTypes: Set(DiscoveredServiceType.allCases),
        includeExtendedPorts: false,
        allowSelfSignedTLS: false
      )
      isScanningAllServices = false
      globalScanResult = res
    }
  }
}

extension DestinationsManagerView {
  private func destinationCard(_ dest: DestinationConfig) -> some View {
    let isPrimary = vm.multiConfig.photos.primaryDestinationID == dest.id
    return RelayCard {
      HStack(alignment: .top, spacing: 12) {
        RelayIconBadge(systemImage: dest.kind.systemImage, tint: dest.kind.tintColor, size: 38)

        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            Text(vm.multiConfig.storageLabel(dest))
              .font(.headline)
            RelayPill(text: dest.kind.displayName, tint: dest.kind.tintColor)
            if isPrimary {
              RelayPill(text: "PHOTOS PRIMARY", tint: .blue, systemImage: "star.fill")
            }
            if !dest.enabled {
              RelayPill(text: "Disabled", tint: .secondary)
            }
          }

          destinationDetails(dest)
        }

        Spacer(minLength: 8)

        HStack(spacing: 6) {
          if !isPrimary {
            Button("Set Primary") {
              vm.setPrimaryPhotosDestination(dest.id)
            }
            .controlSize(.small)
          }

          Button(dest.kind == .smbNAS && !dest.shareEndpoints.isEmpty ? "Test & Mount" : "Test") {
            vm.testDestinationHealth(dest)
          }
          .controlSize(.small)

          Button("Edit") {
            editorMode = .edit(dest)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)

          Button(role: .destructive) {
            pendingDelete = dest
          } label: {
            Image(systemName: "trash")
          }
          .buttonStyle(.borderless)
          .help("Remove destination")
        }
        .disabled(vm.isRunningPhotosTask || vm.isRunningAdditionalSources)
      }

      if let status = vm.destinationHealthResults[dest.id] {
        let isOK = status.hasPrefix("OK")
        HStack(spacing: 8) {
          Image(systemName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(isOK ? .green : .red)
          Text(status)
            .font(.caption)
            .foregroundStyle(isOK ? Color.primary : Color.red)
            .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill((isOK ? Color.green : Color.red).opacity(0.08))
        )
      }
    }
  }

  @ViewBuilder
  private func destinationDetails(_ dest: DestinationConfig) -> some View {
    switch dest.kind {
    case .immich:
      if dest.immichEndpoints.isEmpty {
        Text("No server URLs configured yet — click Edit to add LAN or Tailscale URL.")
          .font(.caption)
          .foregroundStyle(.orange)
      } else {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(dest.immichEndpoints.enumerated()), id: \.element.id) { idx, ep in
            HStack(spacing: 6) {
              Text("#\(idx + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
              RelayPill(text: ep.label, tint: .secondary)
              Text(ImmichDestination.normalizeServerURL(ep.shareURL))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      HStack(spacing: 6) {
        if vm.hasDestinationSecret(account: dest.keychainAccount) {
          RelayPill(text: "API Key Saved", tint: .green, systemImage: "lock.fill")
        } else {
          RelayPill(text: "API Key Missing", tint: .orange, systemImage: "key")
        }
        if dest.immichSyncAlbums { RelayPill(text: "Albums", tint: .secondary) }
        if dest.immichSyncStacks { RelayPill(text: "Stacks", tint: .secondary) }
        if dest.immichSyncTags { RelayPill(text: "Tags", tint: .secondary) }
        if dest.immichSyncPeopleAndFaces { RelayPill(text: "People & Faces", tint: .secondary) }
        if dest.immichAllowSelfSignedTLS { RelayPill(text: "Self-Signed TLS", tint: .orange) }
        if ImmichTwoWaySyncOptions(from: dest).anyEnabled {
          RelayPill(text: "2-Way Sync On", tint: .teal)
        }
      }
      .padding(.top, 2)

    case .smbNAS:
      if !dest.shareEndpoints.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(dest.shareEndpoints.enumerated()), id: \.element.id) { idx, ep in
            HStack(spacing: 6) {
              Text("#\(idx + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
              RelayPill(text: ep.label, tint: .secondary)
              Text(ep.shareURL)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      if !dest.rootPath.isEmpty {
        Text("Mount path: \(dest.rootPath)")
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      HStack(spacing: 6) {
        let sub = dest.archiveSubpath.isEmpty ? "share root" : dest.archiveSubpath
        RelayPill(text: "Subpath: \(sub)", tint: .secondary)
        RelayPill(
          text: dest.requireNetworkFilesystem ? "Network Mount Guard On" : "Mount Guard Off",
          tint: dest.requireNetworkFilesystem ? .green : .secondary
        )
      }

    case .localVolume:
      Text(dest.rootPath.isEmpty ? "(No path set)" : dest.rootPath)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(text: "UUID: \(dest.expectedVolumeUUID ?? "Not Locked")", tint: .teal)

    case .s3Compatible:
      Text("\(dest.s3Endpoint)/\(dest.s3Bucket)/\(dest.s3Prefix)")
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(
        text: vm.hasDestinationSecret(account: dest.keychainAccount)
          ? "Keys in Keychain" : "Keys Missing",
        tint: vm.hasDestinationSecret(account: dest.keychainAccount) ? .green : .orange,
        systemImage: "lock.fill"
      )

    case .restic:
      Text(dest.resticRepo.isEmpty ? "(No repository configured)" : dest.resticRepo)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      RelayPill(
        text: vm.hasDestinationSecret(account: dest.keychainAccount)
          ? "Passphrase in Keychain" : "Passphrase Missing",
        tint: vm.hasDestinationSecret(account: dest.keychainAccount) ? .green : .orange,
        systemImage: "lock.fill"
      )
    }
  }
}
