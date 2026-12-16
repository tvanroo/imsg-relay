import Commander
import Foundation
import IMsgCore
import IMsgRPC
import RelayCore

extension RelayCommand {
  static func runDiscoverSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let allowSelfSigned = values.flag("allowSelfSignedTLS")

    if let probeTarget = values.option("probe"),
      !probeTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      let res = await ImmichEndpointProbe.probe(
        probeTarget,
        allowSelfSignedTLS: allowSelfSigned,
        timeoutSeconds: 2.5
      )
      if runtime.jsonOutput {
        struct ProbeJSON: Encodable {
          let status: String
          let input: String
          let resolvedURL: String?
          let immichVersion: String?
          let detail: String
          let triedURLs: [String]
        }
        try JSONLines.print(
          ProbeJSON(
            status: res.status.rawValue,
            input: res.input,
            resolvedURL: res.resolvedURL,
            immichVersion: res.immichVersion,
            detail: res.detail,
            triedURLs: res.triedURLs
          )
        )
      } else {
        StdoutWriter.writeLine("Status: \(res.status.rawValue)")
        if let resolved = res.resolvedURL {
          StdoutWriter.writeLine("Resolved URL: \(resolved)")
        }
        if let ver = res.immichVersion {
          StdoutWriter.writeLine("Immich Version: \(ver)")
        }
        StdoutWriter.writeLine("Detail: \(res.detail)")
        StdoutWriter.writeLine("Tried: \(res.triedURLs.joined(separator: ", "))")
      }
      if res.status == .unreachable {
        throw ParsedValuesError.invalidOption("Unreachable Immich endpoint: \(probeTarget)")
      }
      return
    }

    let svcArg = (values.option("service") ?? "all").lowercased()
    let serviceTypes: Set<DiscoveredServiceType>
    switch svcArg {
    case "all", "":
      serviceTypes = Set(DiscoveredServiceType.allCases)
    case "immich":
      serviceTypes = [.immich]
    case "smb":
      serviceTypes = [.smbShare]
    case "nfs":
      serviceTypes = [.nfsShare]
    case "s3", "minio":
      serviceTypes = [.s3Compatible]
    default:
      throw ParsedValuesError.invalidOption(
        "service '\(svcArg)' (expected: all | immich | smb | nfs | s3)")
    }

    let engine = ServiceDiscoveryEngine(
      providers: ServiceDiscoveryEngine.defaultProviders(allowSelfSignedTLS: allowSelfSigned),
      transportFactory: { _ in
        URLSessionHTTPTransport(allowSelfSignedTLS: allowSelfSigned)
      }
    )
    let result = await engine.scan(
      options: DiscoveryScanOptions(
        serviceTypes: serviceTypes,
        includeExtendedPorts: values.flag("extendedPorts")
      )
    )

    if runtime.jsonOutput {
      try JSONLines.print(result)
      return
    }

    StdoutWriter.writeLine(
      String(
        format:
          "Discovery finished in %.2fs (LAN hosts=%d, Tailscale peers=%d, Bonjour=%d)",
        result.durationSeconds,
        result.scannedLANHosts,
        result.scannedTailscalePeers,
        result.bonjourCandidates
      )
    )
    if result.services.isEmpty {
      StdoutWriter.writeLine("No matching services found.")
    } else {
      for svc in result.services {
        let verPart = svc.version.map { " \($0)" } ?? ""
        StdoutWriter.writeLine(
          "  [\(svc.serviceType.shortTag)\(verPart)] \(svc.canonicalURL) (\(svc.origin.badgeText) · \(svc.suggestedLabel))"
        )
      }
    }
    for note in result.notes {
      StdoutWriter.writeLine("  Note: \(note)")
    }
  }
}
