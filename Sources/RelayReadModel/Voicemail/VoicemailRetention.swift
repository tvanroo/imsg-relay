#if os(macOS)
  import CryptoKit
  import Foundation
  import RelayCore

  /// A build without Whisper still retires derived text for deleted originals.
  /// This service has no inference entry point or access to the serving cache.
  public struct VoicemailRetention: Sendable {
    private let worker: VoicemailWorker

    public static func existing() throws -> Self? {
      let directory = RelayCorePaths.appSupportDirectory.appendingPathComponent("Voicemail")
      let file = directory.appendingPathComponent("voicemail-transcripts.sqlite")
      var info = stat()
      guard lstat(file.path, &info) == 0 else {
        if errno == ENOENT { return nil }
        throw ReaderError.denied
      }
      guard (info.st_mode & S_IFMT) == S_IFREG else { throw ReaderError.denied }
      return try Self(
        source: .live, directory: directory,
        key: VoicemailKey.deviceKey(purpose: "transcripts", allowCreation: false))
    }

    init(source: VoicemailSource, directory: URL, key: SymmetricKey) throws {
      let privateStore = VoicemailTranscripts()
      privateStore.enable(
        try VoicemailCache(directory: directory, key: key, version: "", membershipOnly: true))
      worker = VoicemailWorker(
        source: source, transcripts: privateStore, enabledAt: .distantPast,
        recognize: { _ in throw ReaderError.unsupported })
    }

    public func reconcile() async throws -> Bool {
      try await worker.reconcile()
    }
  }
#endif
