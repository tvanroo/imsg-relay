import AdditionalSourcesCore
import Commander
import Foundation
import IMsgCore
import RelayCore

extension RelayCommand {
  // Archive CLI overrides narrow saved selections. They never retarget a saved ID,
  // borrow its credentials for a different server, or substitute another destination.
  static func hasArchiveSetup(_ config: MultiRelayConfig) -> Bool {
    // Removing the last destination does not erase its pause or endpoint restrictions.
    let policy = config.routePolicy
    func storage(_ endpoint: CopyEndpoint) -> Bool {
      if case .storage = endpoint { return true }
      return false
    }
    return !config.destinations.isEmpty
      || policy.readDisabled.contains(where: storage)
      || policy.writeDisabled.contains(where: storage)
      || [policy.sourceRefusals, policy.destinationRefusals, policy.paused].contains { routes in
        routes.contains { storage($0.from) || storage($0.to) }
      }
      || ArchiveSource.allCases.contains {
        config.primaryID(for: $0) != nil || !config.secondaryIDs(for: $0).isEmpty
          || config.isEnabled($0)
      }
  }

  static func requestedStorage(
    values: ParsedValues, config: MultiRelayConfig
  ) throws -> DestinationConfig? {
    let options = ["dest", "destID", "endpoint", "immichURL", "immichAPIKeyEnv", "subpath"]
    guard !config.hasAmbiguousStorageIDs,
      options.allSatisfy({ key in
        values.optionValues(key).count <= 1
          && values.option(key)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true
      })
    else {
      throw ParsedValuesError.invalidOption("dest-id (ambiguous storage selection)")
    }
    let id = values.option("destID")
    let path = values.option("dest")
    if !hasArchiveSetup(config) {
      guard id == nil,
        values.option("immichURL") == nil || (path == nil && values.option("endpoint") == nil)
      else { throw ParsedValuesError.invalidOption("dest-id (choose one explicit target)") }
      return nil
    }
    guard options.dropFirst(2).allSatisfy({ values.option($0) == nil }), id == nil || path == nil
    else {
      throw ParsedValuesError.invalidOption("dest-id (saved storage cannot be overridden)")
    }
    if let id {
      guard let match = config.destinations.first(where: { $0.id == id }) else {
        throw ParsedValuesError.invalidOption("dest-id (unknown storage connection)")
      }
      return match
    }
    if let path {
      let target = canonicalRoot(path)
      let matches = config.destinations.filter {
        ($0.kind == .smbNAS || $0.kind == .localVolume) && !$0.rootPath.isEmpty
          && canonicalRoot($0.rootPath) == target
      }
      guard matches.count == 1 else {
        throw ParsedValuesError.invalidOption(
          "dest (select one saved storage connection with --dest-id)")
      }
      return matches[0]
    }
    return nil
  }

  private static func canonicalRoot(_ path: String) -> String {
    URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
  }

  static func photoStorage(
    values: ParsedValues, config: MultiRelayConfig, action: String
  ) throws -> DestinationConfig? {
    let requested = try requestedStorage(values: values, config: config)
    let writes = ["pilot", "backfill", "reconcile", "two-way-sync"].contains(action)
    let importing = action == "two-way-sync"
    let blocked = ParsedValuesError.invalidOption(
      "dest-id (choose an active photo flow in the correct direction)")
    guard hasArchiveSetup(config) else {
      if writes {
        let immich = values.option("immichURL") != nil
        let target = CopyEndpoint.storage(immich ? "cli-immich" : "cli-primary")
        guard immich || values.option("dest") != nil || values.option("endpoint") != nil,
          importing
            ? (immich && config.routePolicy.permits(from: target, to: .photos))
            : config.routePolicy.permits(from: .photos, to: target)
        else { throw blocked }
      }
      return nil
    }
    let selected =
      requested ?? config.destinations.first { $0.id == config.primaryID(for: .photos) }
    guard let selected, selected.enabled else {
      if !writes && requested == nil { return nil }
      throw blocked
    }
    if writes {
      let allowed =
        importing
        ? config.activeImport(from: selected.id) != nil
        : config.activeDestinations(for: .photos).contains { $0.id == selected.id }
      guard allowed else { throw blocked }
    }
    return selected
  }

  struct SourceCopy {
    let destination: DestinationConfig
    let sources: [ArchiveSource]
  }

  static func sourceCopies(
    values: ParsedValues, config: MultiRelayConfig, status: Bool = false
  ) throws -> [SourceCopy] {
    let requested = try requestedStorage(values: values, config: config)
    let all: [ArchiveSource] = [.voiceMemos, .notes, .contacts]
    guard
      ["endpoint", "immichURL", "immichAPIKeyEnv", "subpath"].allSatisfy({
        values.option($0) == nil
      })
    else {
      throw ParsedValuesError.invalidOption(
        "dest (use --dest-id or a single filesystem path for sources)")
    }
    guard hasArchiveSetup(config) else {
      guard let path = values.option("dest") else {
        if status { return [] }
        throw ParsedValuesError.missingOption("dest")
      }
      let id = "cli-" + DigestUtils.sha256Hex(string: canonicalRoot(path))
      let sources = all.filter { config.routePolicy.permits(from: $0.endpoint, to: .storage(id)) }
      guard status || !sources.isEmpty else {
        throw ParsedValuesError.invalidOption("dest (all source flows are blocked)")
      }
      return [
        SourceCopy(
          destination: DestinationConfig(id: id, name: path, kind: .smbNAS, rootPath: path),
          sources: status ? all : sources)
      ]
    }
    let copies: [SourceCopy] = (requested.map { [$0] } ?? config.destinations).compactMap { dest in
      let sources = all.filter { source in
        if status { return source.accepts(dest.kind) && config.routes(source, to: dest.id) }
        return config.activeDestinations(for: source).contains { $0.id == dest.id }
      }
      return sources.isEmpty ? nil : SourceCopy(destination: dest, sources: sources)
    }
    guard !copies.isEmpty || (status && requested == nil) else {
      throw ParsedValuesError.invalidOption("dest-id (no eligible source routes for this storage)")
    }
    return copies
  }

  static func savedArchive(_ config: DestinationConfig, requireNetwork: Bool) throws
    -> any ArchiveDestination
  {
    let invalid = ParsedValuesError.invalidOption("dest-id (check the saved storage settings)")
    switch config.kind {
    case .smbNAS:
      guard !config.rootPath.isEmpty || !config.shareEndpoints.isEmpty else { throw invalid }
      let root =
        config.rootPath.isEmpty
        ? RelayCorePaths.managedMountsDirectory.appendingPathComponent(config.id, isDirectory: true)
        : URL(fileURLWithPath: config.rootPath, isDirectory: true)
      return AtomicFilesystemDestination(
        id: config.id, name: config.name, rootURL: root, shareEndpoints: config.shareEndpoints,
        archiveSubpath: config.archiveSubpath, autoMountEnabled: config.autoMountEnabled,
        requireNetworkFilesystem: requireNetwork || config.requireNetworkFilesystem
          || !config.shareEndpoints.isEmpty,
        expectedVolumeUUID: config.expectedVolumeUUID)
    case .localVolume:
      guard !requireNetwork, !config.rootPath.isEmpty else { throw invalid }
      return LocalVolumeDestination(
        id: config.id, name: config.name,
        rootURL: URL(fileURLWithPath: config.rootPath, isDirectory: true),
        expectedVolumeUUID: config.expectedVolumeUUID ?? "")
    case .s3Compatible:
      guard !requireNetwork else { throw invalid }
      return S3CompatibleDestination(
        id: config.id, name: config.name, endpoint: config.s3Endpoint, bucket: config.s3Bucket,
        region: config.s3Region, prefix: config.s3Prefix, forcePathStyle: config.s3ForcePathStyle,
        keychainAccount: config.keychainAccount, credentialProvider: KeychainS3CredentialProvider())
    case .restic:
      guard !requireNetwork else { throw invalid }
      return ResticDestination(
        id: config.id, name: config.name, repository: config.resticRepo,
        binaryPath: config.resticBinaryPath,
        keychainAccount: config.keychainAccount)
    case .immich:
      throw invalid
    }
  }
}
