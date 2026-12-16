import PhotosRelayCore
import RelayCore
import SwiftUI

extension DestinationEditorSheet {
  // MARK: - Ordered Endpoints Helper Views

  func orderedEndpointList(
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

  func addEndpointRow(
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
  func discoveryResultsPanel(for types: Set<DiscoveredServiceType>) -> some View {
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
}

extension DestinationEditorSheet {
  func scanNetwork(serviceTypes: Set<DiscoveredServiceType>) {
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
      let networkCounts =
        "(LAN hosts=\(res.scannedLANHosts), Tailscale peers=\(res.scannedTailscalePeers))"
      scanSummaryNote =
        res.services.isEmpty
        ? "Scan finished in \(elapsed) \(networkCounts) — no matching services found."
        : "Found \(res.services.count) service(s) in \(elapsed) \(networkCounts)."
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
}
