#if os(macOS)
  import Foundation
  import IMsgRelayCore

  public struct VoicemailCopyConsent: Codable, Equatable, Sendable {
    public let revision: UUID
    public let since: Date
    public let reviewAudio: Bool
    // Legacy ledgers use the initial consent revision. A change in audio preference
    // invalidates previews and recording decisions, but keeps approved history.
    private var historyAuthorization: UUID?
    var historyRevision: UUID { historyAuthorization ?? revision }

    public func reviewingAudio(_ enabled: Bool) -> Self {
      guard reviewAudio != enabled else { return self }
      var updated = Self(since: since, reviewAudio: enabled, needsSetup: needsSetup == true)
      updated.historyAuthorization = historyRevision
      return updated
    }

    // Old consents already have a ledger. Never recreate it if it disappears.
    public private(set) var needsSetup: Bool?
    public func ready() -> Self {
      var saved = self
      saved.needsSetup = nil
      return saved
    }
    public init(since: Date = Date(), reviewAudio: Bool, needsSetup: Bool = false) {
      self.needsSetup = needsSetup ? true : nil
      self.revision = UUID()
      self.since = since
      self.reviewAudio = reviewAudio
    }
  }

  /// Preview and delivery share eligibility, redaction and message formatting.
  /// No transcript, caller or recording is retained in the preview.
  struct VoicemailArchiveContent {
    private let item: LocalVoicemail
    private let whisper: String?
    private let apple: String?
    let canReviewAudio: Bool

    init?(_ item: LocalVoicemail, cached: (whisper: String?, pending: Bool, withholdAudio: Bool)) {
      guard !cached.pending else { return nil }
      let whisper = cached.whisper.flatMap(VoicemailTranscripts.redact)
      let apple = item.appleText.flatMap(VoicemailTranscripts.redact)
      guard apple != nil || whisper != nil else { return nil }
      self.item = item
      self.whisper = whisper
      self.apple = apple
      canReviewAudio =
        !cached.withholdAudio && (item.appleText == nil || apple != nil)
        && (cached.whisper == nil || whisper != nil)
    }

    func message(reference: String, audio: Data?) throws -> Data {
      guard audio == nil || canReviewAudio else { throw ReaderError.denied }
      return try EmailBuilder.voicemail(
        reference: reference, date: item.date, duration: item.duration, maskedCaller: item.caller,
        whisper: whisper, apple: apple, audio: audio,
        fileExtension: item.audioURL?.pathExtension.lowercased())
    }

    func estimatedBytes(reference: String, reviewAudio: Bool) throws -> Int64 {
      let text = Int64(try message(reference: reference, audio: nil).count)
      // Only inspect metadata for a prospective attachment. Final review, audio
      // verification and the per-recording decision still happen at delivery.
      guard reviewAudio, canReviewAudio, let url = item.audioURL,
        let metadata = try? ReaderPrivacy.regularFile(url),
        metadata.st_size > 0, metadata.st_size <= 10_000_000
      else { return text }
      let base64Bytes = ((Int64(metadata.st_size) + 2) / 3) * 4
      return text + 512 + base64Bytes + base64Bytes / 76
    }
  }
#endif
