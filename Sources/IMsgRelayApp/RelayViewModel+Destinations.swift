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

extension RelayViewModel {
  func addEndpoint(to destinationID: String, label: String, shareURL: String) {
    let trimmedURL = shareURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedURL.isEmpty,
      let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID })
    else { return }
    let effectiveLabel =
      label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Endpoint \(multiConfig.destinations[idx].shareEndpoints.count + 1)" : label
    multiConfig.destinations[idx].shareEndpoints.append(
      NetworkShareEndpoint(label: effectiveLabel, shareURL: trimmedURL)
    )
    saveMultiConfig()
  }

  func removeEndpoint(from destinationID: String, endpointID: String) {
    guard let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID }) else {
      return
    }
    multiConfig.destinations[idx].shareEndpoints.removeAll { $0.id == endpointID }
    saveMultiConfig()
  }

  func addImmichEndpoint(to destinationID: String, label: String, serverURL: String) {
    let normalizedURL = ImmichDestination.normalizeServerURL(serverURL)
    guard !normalizedURL.isEmpty,
      let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID })
    else { return }
    let effectiveLabel =
      label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Server \(multiConfig.destinations[idx].immichEndpoints.count + 1)"
      : label.trimmingCharacters(in: .whitespacesAndNewlines)
    multiConfig.destinations[idx].immichEndpoints.append(
      NetworkShareEndpoint(label: effectiveLabel, shareURL: normalizedURL)
    )
    saveMultiConfig()
  }

  @discardableResult
  func upsertDestination(
    _ config: DestinationConfig,
    makePhotosPrimary: Bool? = nil
  ) -> Bool {
    guard multiConfigReadable, !config.id.isEmpty else {
      lastError = "Check storage settings and try again."
      return false
    }
    let previous = multiConfig
    if let idx = multiConfig.destinations.firstIndex(where: { $0.id == config.id }) {
      multiConfig.destinations[idx] = config
    } else {
      multiConfig.destinations.append(config)
    }

    if let makePhotosPrimary {
      if makePhotosPrimary {
        multiConfig.selectPrimary(config.id, for: .photos)
      } else if multiConfig.photos.primaryDestinationID == config.id {
        multiConfig.selectPrimary(nil, for: .photos)
      }
    }

    guard saveMultiConfig() else {
      multiConfig = previous
      return false
    }
    appendUnifiedEvent(
      PipelineEvent(
        pipelineID: "destinations",
        level: .info,
        summary: "Saved destination '\(config.name)' (\(config.kind.displayName))"
      ))
    return true
  }

  func deleteDestination(id: String) {
    let previous = multiConfig
    multiConfig.removeStorage(id)
    guard saveMultiConfig() else {
      multiConfig = previous
      return
    }
    destinationHealthResults.removeValue(forKey: id)
  }

  func hasDestinationSecret(account: String) -> Bool {
    DestinationSecretStore().hasSecret(account: account)
  }

  func testDraftDestination(
    _ cfg: DestinationConfig,
    transientImmichAPIKey: String? = nil,
    transientS3AccessKey: String? = nil,
    transientS3SecretKey: String? = nil,
    transientResticPassword: String? = nil
  ) async -> Result<String, Error> {
    do {
      let dest = try makeDestination(
        from: cfg,
        transientImmichAPIKey: transientImmichAPIKey,
        transientS3AccessKey: transientS3AccessKey,
        transientS3SecretKey: transientS3SecretKey,
        transientResticPassword: transientResticPassword
      )
      let health = try await dest.checkHealth()
      return .success(health.detail)
    } catch {
      return .failure(error)
    }
  }

  func probeImmichEndpoint(
    _ raw: String,
    allowSelfSignedTLS: Bool
  ) async -> EndpointProbeResult {
    await ImmichEndpointProbe.probe(
      raw,
      allowSelfSignedTLS: allowSelfSignedTLS,
      timeoutSeconds: 2.2
    )
  }

  func scanNetworkForServices(
    serviceTypes: Set<DiscoveredServiceType> = Set(DiscoveredServiceType.allCases),
    includeExtendedPorts: Bool = false,
    allowSelfSignedTLS: Bool = false
  ) async -> DiscoveryScanResult {
    let engine = ServiceDiscoveryEngine(
      providers: ServiceDiscoveryEngine.defaultProviders(allowSelfSignedTLS: allowSelfSignedTLS),
      transportFactory: { _ in
        URLSessionHTTPTransport(allowSelfSignedTLS: allowSelfSignedTLS)
      }
    )
    let options = DiscoveryScanOptions(
      serviceTypes: serviceTypes,
      includeBonjour: true,
      includeLANSubnet: true,
      includeTailscale: true,
      includeExtendedPorts: includeExtendedPorts
    )
    return await engine.scan(options: options)
  }

  func removeImmichEndpoint(from destinationID: String, endpointID: String) {
    guard let idx = multiConfig.destinations.firstIndex(where: { $0.id == destinationID }) else {
      return
    }
    multiConfig.destinations[idx].immichEndpoints.removeAll { $0.id == endpointID }
    saveMultiConfig()
  }

  func setPrimaryPhotosDestination(_ destinationID: String) {
    let previous = multiConfig
    multiConfig.selectPrimary(destinationID, for: .photos)
    guard multiConfig.primaryID(for: .photos) == destinationID, saveMultiConfig() else {
      multiConfig = previous
      return
    }
    appendUnifiedEvent(
      PipelineEvent(
        pipelineID: "photos_archive", level: .info,
        summary: "Set Photos primary destination to \(destinationID)"))
  }

  private func saveDestinationSecret(_ data: Data, account: String) throws {
    guard multiConfigReadable, let savedAssistantLibrary,
      !isRunningPhotosTask, livePhotoTransfers == 0, !isRunningAdditionalSources
    else {
      throw DestinationError.invalidConfiguration(
        "Finish any active transfers before saving credentials.")
    }
    if let stopped = try multiConfigStore.prepareForCredentialChange(
      account: account, in: multiConfig, checking: savedAssistantLibrary)
    {
      self.savedAssistantLibrary = stopped.assistantLibraryState
      multiConfig = stopped
    }
    try DestinationSecretStore().saveSecret(data, account: account)
  }

  @discardableResult
  func saveImmichAPIKey(account: String, apiKey: String) -> Bool {
    let clean = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return true }
    do {
      try saveDestinationSecret(Data(clean.utf8), account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved Immich API Key to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  func testDestinationHealth(_ destConfig: DestinationConfig) {
    destinationHealthResults[destConfig.id] = "Probing endpoints & mounting…"
    Task {
      do {
        let dest = try makeDestination(from: destConfig)
        let health = try await dest.checkHealth()
        destinationHealthResults[destConfig.id] = "OK: \(health.detail)"
      } catch {
        destinationHealthResults[destConfig.id] = "ERROR: \(error.localizedDescription)"
      }
    }
  }

  func detectVolumeUUID(forPath path: String) -> String? {
    AtomicFilesystemDestination.defaultVolumeUUID(for: URL(fileURLWithPath: path))
  }

  @discardableResult
  func saveS3Credentials(account: String, accessKeyID: String, secretKey: String) -> Bool {
    do {
      let creds = S3Credentials(accessKeyID: accessKeyID, secretAccessKey: secretKey)
      let data = try JSONEncoder().encode(creds)
      try saveDestinationSecret(data, account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved S3 credentials to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func saveResticPassword(account: String, password: String) -> Bool {
    do {
      try saveDestinationSecret(Data(password.utf8), account: account)
      appendUnifiedEvent(
        PipelineEvent(
          pipelineID: "destinations", level: .info,
          summary: "Saved Restic passphrase to Keychain for '\(account)'"))
      return true
    } catch {
      lastError = error.localizedDescription
      return false
    }
  }
}
