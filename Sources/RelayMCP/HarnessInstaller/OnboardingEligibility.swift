import Foundation
import IMsgRelayCore
import RelayCore

/// Deterministic first-run check for whether the onboarding wizard should open automatically.
/// Existing installs (either legacy `imsg-relay` or `mac-relay` configs) and completed/skipped
/// installs always land directly on Overview.
public enum OnboardingEligibility {
  public static func shouldShowOnboarding(
    legacyConfigURL: URL = RelayPaths.configFile,
    multiConfigURL: URL = RelayCorePaths.configFile,
    completionMarkerURL: URL = RelayCorePaths.onboardingCompletedMarker,
    fileManager: FileManager = .default
  ) -> Bool {
    !fileManager.fileExists(atPath: legacyConfigURL.path)
      && !fileManager.fileExists(atPath: multiConfigURL.path)
      && !fileManager.fileExists(atPath: completionMarkerURL.path)
  }

  public static func shouldShowWizard(
    legacyConfigURL: URL = RelayPaths.configFile,
    multiConfigURL: URL = RelayCorePaths.configFile,
    completionMarkerURL: URL = RelayCorePaths.onboardingCompletedMarker,
    fileManager: FileManager = .default
  ) -> Bool {
    shouldShowOnboarding(
      legacyConfigURL: legacyConfigURL,
      multiConfigURL: multiConfigURL,
      completionMarkerURL: completionMarkerURL,
      fileManager: fileManager
    )
  }

  public static func markCompleted(
    at completionMarkerURL: URL = RelayCorePaths.onboardingCompletedMarker,
    writer: AtomicConfigWriter = AtomicConfigWriter()
  ) throws {
    let existing = try writer.readExisting(at: completionMarkerURL)
    if existing.data != nil {
      return
    }
    let payload = Data("completed\n".utf8)
    try writer.writeAtomically(
      payload,
      to: completionMarkerURL,
      expectedPreimageSHA256: existing.sha256,
      defaultMode: 0o600
    ) { tempURL in
      let readBack = try Data(contentsOf: tempURL)
      guard !readBack.isEmpty else {
        throw AtomicConfigWriterError.validationFailed("Onboarding marker must not be empty.")
      }
    }
  }
}
