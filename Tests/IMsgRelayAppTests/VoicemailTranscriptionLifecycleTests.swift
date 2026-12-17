#if os(macOS)
  import Foundation
  import RelayReadModel
  import Testing

  @testable import IMsgRelayApp

  @MainActor
  struct VoicemailTranscriptionLifecycleTests {
    private final class Attempts: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0

      func clear() throws {
        let attempt = lock.withLock {
          count += 1
          return count
        }
        if attempt == 1 { throw CocoaError(.fileWriteNoPermission) }
      }
    }

    @Test func unsupportedBuildRetainsChoiceAndClearsExactlyOncePerAttempt() async throws {
      let suite = "VoicemailTranscriptionTests." + UUID().uuidString
      let defaults = try #require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let activation = VoicemailTranscripts.activationKey
      defaults.set(Date(), forKey: activation)
      let transcripts = VoicemailTranscripts()
      let attempts = Attempts()
      let controller = VoicemailTranscriptionController(
        defaults: defaults, transcripts: transcripts, model: nil,
        clearData: { try attempts.clear() }, openRetention: { nil })
      let item = LocalVoicemail(
        id: "fixture", date: Date(), duration: 4, caller: nil, appleText: "Test message",
        audioURL: nil)
      controller.start()
      #expect(controller.enabled && controller.unavailable != nil)
      #expect(defaults.object(forKey: activation) is Date)
      let appleOnly = transcripts.archiveLookup(for: item)
      #expect(!appleOnly.pending && appleOnly.whisper == nil && appleOnly.withholdAudio)
      controller.disable()
      let first = try #require(controller.clearing)
      controller.disable()
      controller.enable()
      #expect(controller.clearing == first)
      #expect(!controller.enabled && controller.preparing && !controller.needsRetry)
      #expect(transcripts.archiveLookup(for: item).pending)
      await first.value
      #expect(!controller.enabled && controller.needsRetry && !controller.canEnable)
      #expect(defaults.bool(forKey: "voicemail.transcription.clearPending"))
      #expect(transcripts.archiveLookup(for: item).pending)
      controller.disable()
      let second = try #require(controller.clearing)
      await second.value
      #expect(!controller.needsRetry && !controller.preparing && controller.clearing == nil)
      #expect(!defaults.bool(forKey: "voicemail.transcription.clearPending"))
      #expect(defaults.object(forKey: activation) == nil)
      #expect(!transcripts.archiveLookup(for: item).pending)
    }
  }
#endif
