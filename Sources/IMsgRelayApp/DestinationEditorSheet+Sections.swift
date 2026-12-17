import PhotosRelayCore
import RelayCore
import SwiftUI

extension DestinationEditorSheet {
  // MARK: - Kind Picker & General

  var kindSelectorSection: some View {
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

  var generalSection: some View {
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

  var immichSection: some View {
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

      immichCredentialsSection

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

  var networkShareSection: some View {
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

  // MARK: - Local Volume / S3

  var localVolumeSection: some View {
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

  var s3Section: some View {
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

      s3CredentialsSection
    }
  }
}

struct DestinationTestResult: View {
  let msg: String
  let testSucceeded: Bool

  var body: some View {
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
}
