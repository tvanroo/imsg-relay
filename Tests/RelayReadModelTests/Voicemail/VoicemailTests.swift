#if os(macOS)
  import AVFoundation
  import CryptoKit
  import Foundation
  import Testing
  @testable import RelayReadModel

  final class SyntheticVoicemailCaption: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let text: Any
    let key: String
    init(_ text: Any, key: String) {
      self.text = text
      self.key = key
    }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) { coder.encode(text, forKey: key) }
  }

  struct VoicemailFixture {
    let root: URL
    let source: VoicemailSource
    let id = "12345678-1234-1234-1234-123456789ABC"
    let call = "11111111-2222-3333-4444-555555555555"
    let cache: URL
    let key = SymmetricKey(size: .bits256)
    let texts = VoicemailTranscripts()

    static func transcript(_ text: Any, name: String = "TUCaption") -> Data {
      let coder = NSKeyedArchiver(requiringSecureCoding: true)
      coder.setClassName(name, for: SyntheticVoicemailCaption.self)
      let key = name == "TUCaption" ? "text" : "transcriptionString"
      let object = SyntheticVoicemailCaption(text, key: key)
      if name == "TUCaption" {
        coder.encode([object], forKey: NSKeyedArchiveRootObjectKey)
      } else {
        coder.encode(object, forKey: NSKeyedArchiveRootObjectKey)
      }
      coder.finishEncoding()
      return coder.encodedData
    }

    init() throws {
      root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent(UUID().uuidString)
      cache = root.appendingPathComponent("Cache")
      let assets = root.appendingPathComponent("Assets/12")
      try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
      try Data("synthetic only".utf8).write(to: assets.appendingPathComponent("\(id).m4a"))
      let db = root.appendingPathComponent("Source.sqlite")
      let data = Self.transcript("Synthetic Apple text").map { String(format: "%02x", $0) }.joined()
      try ReaderFixture.database(
        db,
        """
        CREATE TABLE ZSTOREDMESSAGE (
          Z_PK INTEGER PRIMARY KEY, ZRECORDUUID BLOB, ZCALLUUID BLOB, ZDATECREATED REAL, ZDURATION REAL,
          ZMESSAGETYPE INTEGER, ZMAILBOXTYPE INTEGER, ZDATEDELETED REAL, ZISSENSITIVE INTEGER,
          ZPROVIDER TEXT, ZFROM TEXT, ZFILETYPE TEXT, ZTRANSCRIPT BLOB);
        CREATE INDEX messages ON ZSTOREDMESSAGE(ZRECORDUUID);
        CREATE INDEX calls ON ZSTOREDMESSAGE(ZCALLUUID);
        INSERT INTO ZSTOREDMESSAGE VALUES(1, X'12345678123412341234123456789ABC', X'11111111222233334444555555555555',
          555555555, 12, 0, 0, NULL, 0, 'com.apple.coretelephony', '15550101111', 'm4a', X'\(data)');
        """)
      source = VoicemailSource(database: db)
      try reload()
    }

    func reload() throws {
      texts.enable(try VoicemailCache(directory: cache, key: key, version: "synthetic"))
    }

    func worker(
      _ recognize: @escaping VoicemailWorker.Recognizer = { _ in "Synthetic local words" }
    ) -> VoicemailWorker {
      VoicemailWorker(source: source, transcripts: texts, enabledAt: Date(), recognize: recognize)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
  }

  struct VoicemailTests {
    @Test func appleArchiveFormatsAndBoundaries() throws {
      let vm = VoicemailFixture.self
      #expect(VoicemailAppleText.decode(vm.transcript(["first", "second"])) == "first second")
      #expect(
        VoicemailAppleText.decode(vm.transcript("alternate", name: "VMVoicemailTranscript"))
          == "alternate")
      #expect(VoicemailAppleText.decode(vm.transcript("...")) == nil)
      #expect(
        VoicemailAppleText.decode(vm.transcript("unexpected", name: "UnsupportedMessage")) == nil)
      #expect(VoicemailAppleText.decode(Data(repeating: 0, count: 262145)) == nil)
      #expect(VoicemailAppleText.decode(Data([1, 2, 3])) == nil)
      #expect(VoicemailTranscripts.redact("your verification code is 123456") == nil)
    }

    @Test func lookupRequiresUnambiguousEligiblePhoneMessage() throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let source = fixture.source
      let message = try #require(try source.entry(callID: fixture.call))
      #expect(message.id == fixture.id)
      #expect(message.caller == "•••1111")
      #expect(message.appleText == "Synthetic Apple text")
      #expect(try source.identities(callIDs: [fixture.call]) == [fixture.call: fixture.id])
      try ReaderFixture.database(
        source.database,
        """
        INSERT INTO ZSTOREDMESSAGE SELECT 2, randomblob(16), ZCALLUUID, ZDATECREATED, ZDURATION, ZMESSAGETYPE,
          ZMAILBOXTYPE, ZDATEDELETED, ZISSENSITIVE, ZPROVIDER, ZFROM, ZFILETYPE, ZTRANSCRIPT FROM ZSTOREDMESSAGE;
        """)
      #expect(try source.entry(callID: fixture.call) == nil)
      #expect(try source.identities(callIDs: [fixture.call]).isEmpty)
      try ReaderFixture.database(source.database, "DELETE FROM ZSTOREDMESSAGE WHERE Z_PK=2")
      for assignment in [
        "ZISSENSITIVE=1", "ZDATEDELETED=123", "ZMAILBOXTYPE=2", "ZMAILBOXTYPE=1",
        "ZMESSAGETYPE=2", "ZISSENSITIVE=NULL", "ZFILETYPE='../m4a'", "ZPROVIDER='other'",
      ] {
        try ReaderFixture.database(
          source.database,
          """
          UPDATE ZSTOREDMESSAGE SET ZISSENSITIVE=0, ZDATEDELETED=NULL, ZMAILBOXTYPE=0, ZMESSAGETYPE=0, ZFILETYPE='m4a';
          UPDATE ZSTOREDMESSAGE SET \(assignment);
          """)
        #expect(try source.entry(id: fixture.id) == nil)
        #expect(try source.page(cursor: nil).items.isEmpty)
      }
    }

    @Test func encryptedQueueSurvivesRestartAndPurgesAfterDeletion() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let item = try #require(try fixture.source.entry(id: fixture.id))
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(fixture.texts.lookup(for: item).pending)
      #expect(fixture.texts.text(for: item)?.contains("Synthetic Apple text") == true)
      await worker.setPaused(true)
      #expect(try await !worker.processOne())
      await worker.setPaused(false)
      #expect(try await worker.processOne())
      try fixture.reload()
      try await worker.reconcile()
      #expect(try await !worker.processOne())
      #expect(
        fixture.texts.text(for: item)
          == "Whisper\nSynthetic local words\n\nApple\nSynthetic Apple text")
      let cache = fixture.cache.appendingPathComponent("voicemail-transcripts.sqlite")
      let raw = try Data(contentsOf: cache)
      for marker in ["Synthetic Apple", "Synthetic local", fixture.id, "15550101111"] {
        #expect(raw.range(of: Data(marker.utf8)) == nil)
      }
      let permissions = try FileManager.default.attributesOfItem(atPath: cache.path)
      #expect((permissions[.posixPermissions] as? Int) == 0o600)
      let original = fixture.source.database
      let unavailable = original.appendingPathExtension("offline")
      try FileManager.default.moveItem(at: original, to: unavailable)
      await #expect(throws: ReaderError.self) { try await worker.reconcile() }
      #expect(try await worker.progress().completed == 1)
      try FileManager.default.moveItem(at: unavailable, to: original)
      try ReaderFixture.database(original, "DELETE FROM ZSTOREDMESSAGE")
      try await worker.reconcile()
      #expect(try await worker.progress().total == 0)
      #expect(fixture.texts.lookup(for: item).whisper == nil)
    }

    @Test func changedMediaInvalidatesTextAndRetryBacksOff() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let item = try #require(try fixture.source.entry(id: fixture.id))
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      let url = try #require(item.audioURL)
      try Data("replacement".utf8).write(to: url)
      #expect(fixture.texts.lookup(for: item).whisper == nil)
      let failing = fixture.worker { _ in throw ReaderError.busy }
      try await failing.reconcile()
      let now = Date()
      #expect(try await failing.processOne(now: now))
      #expect(try await !failing.processOne(now: now))
      #expect(try await failing.processOne(now: now.addingTimeInterval(61)))
      try await failing.stop()
      #expect(!fixture.texts.lookup(for: item).pending)
    }

    @Test func noCommitAfterDeletionDuringRecognition() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let db = fixture.source.database
      let worker = fixture.worker { _ in
        try ReaderFixture.database(db, "UPDATE ZSTOREDMESSAGE SET ZMAILBOXTYPE=2")
        return "obsolete"
      }
      try await worker.reconcile()
      #expect(try await !worker.processOne())
      #expect(try await worker.progress().total == 0)
    }

    @Test func newestJobCanRunBeforeHistorySettlesWithoutIgnoringPauseOrBackoff() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let db = fixture.source.database
      try ReaderFixture.database(
        db,
        """
        UPDATE ZSTOREDMESSAGE SET Z_PK=28;
        WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n < 27)
        INSERT INTO ZSTOREDMESSAGE (Z_PK,ZMAILBOXTYPE,ZISSENSITIVE) SELECT n,2,1 FROM seq;
        """)
      let worker = fixture.worker { _ in throw ReaderError.busy }
      let now = Date()
      #expect(try await worker.reconcile())
      #expect(try await worker.progress(now: now).hasDueWork)
      await worker.setPaused(true)
      #expect(try await !worker.processOne(now: now))
      try ReaderFixture.database(db, "UPDATE ZSTOREDMESSAGE SET ZMAILBOXTYPE=1 WHERE Z_PK=27")
      #expect(try await worker.reconcile())
      await worker.setPaused(false)
      #expect(try await worker.processOne(now: now))
      #expect(try await !worker.progress(now: now).hasDueWork)
      #expect(try await !worker.processOne(now: now.addingTimeInterval(59)))
      #expect(try await worker.progress(now: now.addingTimeInterval(60)).hasDueWork)
      let resumed = fixture.worker()
      #expect(try await resumed.reconcile())
      #expect(try await resumed.processOne(now: now.addingTimeInterval(60)))
      #expect(try await resumed.progress().completed == 1)
      #expect(try await !resumed.reconcile())
      #expect(try await !resumed.progress().hasDueWork)
    }

    @Test func incompleteReconciliationNeverPurgesOlderRows() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let worker = fixture.worker()
      try await worker.reconcile()
      #expect(try await worker.processOne())
      let db = fixture.source.database
      try ReaderFixture.database(
        db,
        """
        DELETE FROM ZSTOREDMESSAGE;
        WITH RECURSIVE seq(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM seq WHERE n < 26)
        INSERT INTO ZSTOREDMESSAGE (Z_PK,ZMAILBOXTYPE,ZISSENSITIVE)
        SELECT n,2,1 FROM seq;
        """)
      #expect(try await worker.reconcile())
      #expect(try await worker.progress().completed == 1)
      try ReaderFixture.database(db, "UPDATE ZSTOREDMESSAGE SET ZMAILBOXTYPE=1 WHERE Z_PK=26")
      #expect(try await worker.reconcile())
      #expect(try await worker.progress().completed == 1)
      #expect(try await !worker.reconcile())
      #expect(try await worker.progress().total == 0)
    }

    @Test func sensitiveWhisperNeverBecomesSearchableOrReleasesAudio() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let worker = fixture.worker { _ in "Your verification code is 123456" }
      let item = try #require(try fixture.source.entry(id: fixture.id))
      try await worker.reconcile()
      let now = Date()
      for attempt in 0..<6 {
        #expect(try await worker.processOne(now: now.addingTimeInterval(Double(attempt * 2000))))
      }
      let cached = fixture.texts.archiveLookup(for: item)
      #expect(cached.whisper == nil)
      #expect(cached.withholdAudio)
      #expect(!cached.pending)
      #expect(try await worker.progress().failed == 1)
      #expect(fixture.texts.text(for: item) == "Apple\nSynthetic Apple text")
      try await worker.retry()
      try await worker.reconcile()
      #expect(fixture.texts.archiveLookup(for: item).pending)
    }

    @Test func syntheticAudioOnlyAndRejectedMedia() async throws {
      let fixture = try VoicemailFixture()
      defer { fixture.cleanup() }
      let item = try #require(try fixture.source.entry(id: fixture.id))
      let url = try #require(item.audioURL)
      await #expect(throws: ReaderError.self) { try await item.verifiedAudio() }
      try Self.writeSyntheticAudio(url)
      let verified = try await item.verifiedAudio()
      #expect(verified == (try Data(contentsOf: url)))
      // Payload sizing only. No client acceptance or safety claim follows from base64 encoding.
      #expect(verified.count <= 300_000)
      #expect(Data(base64Encoded: verified.base64EncodedString()) == verified)
      #expect(Data(repeating: 0, count: 300_000).base64EncodedString().utf8.count == 400_000)
      try FileManager.default.removeItem(at: url)
      try FileManager.default.createSymbolicLink(
        at: url, withDestinationURL: fixture.source.database)
      await #expect(throws: ReaderError.self) { try await item.verifiedAudio() }
    }

    static func writeSyntheticAudio(_ url: URL) throws {
      let output = try AVAudioFile(
        forWriting: url,
        settings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
          AVEncoderBitRateKey: 32000,
        ])
      let pcm = try #require(
        AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 192000))
      pcm.frameLength = pcm.frameCapacity
      let samples = try #require(pcm.floatChannelData?[0])
      for index in 0..<Int(pcm.frameLength) {
        samples[index] = 0.01 * sin(Float(index) * 0.1)
      }
      try output.write(from: pcm)
    }

    @Test func modelManifestRejectsUnboundedOrUnverifiedDownloads() throws {
      let names =
        ["AudioEncoder", "TextDecoder", "MelSpectrogram"].flatMap { module in
          ["coremldata.bin", "model.mil", "weights/weight.bin", "metadata.json"].map {
            module + ".mlmodelc/" + $0
          }
        } + ["tokenizer.json", "tokenizer_config.json"]
      func fixture(paths: [String], size: Int) -> VoicemailModel {
        VoicemailModel(
          name: "openai_whisper-large-v3-v20240930_626MB",
          revision: String(repeating: "a", count: 40),
          tokenizerRevision: String(repeating: "b", count: 40),
          files: paths.map {
            .init(path: $0, sha256: String(repeating: "0", count: 64), bytes: size)
          })
      }
      try fixture(paths: names, size: 1).validate()
      #expect(throws: ReaderError.self) {
        try fixture(paths: names + ["../file"], size: 10).validate()
      }
      #expect(throws: ReaderError.self) { try fixture(paths: names, size: 200_000_001).validate() }
      #expect(throws: ReaderError.self) {
        try fixture(paths: Array(names.dropLast()), size: 1).validate()
      }
    }
  }
#endif
