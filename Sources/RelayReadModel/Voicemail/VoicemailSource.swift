#if os(macOS)
  import AVFoundation
  import CryptoKit
  import Foundation

  /// Access is local to the signed app. Never put identifiers or asset URLs on the wire.
  public struct LocalVoicemail: Sendable {
    public let id: String
    public let date: Date
    public let duration: Double
    public let caller: String?
    public let appleText: String?
    public let audioURL: URL?

    public init(
      id: String, date: Date, duration: Double, caller: String?, appleText: String?, audioURL: URL?
    ) {
      self.id = id
      self.date = date
      self.duration = duration
      self.caller = caller
      self.appleText = appleText
      self.audioURL = audioURL
    }

    /// Recheck the exact matched asset before processing or presenting it for local approval.
    public func verifiedAudio() async throws -> Data {
      guard let url = audioURL, ["amr", "m4a", "mov"].contains(url.pathExtension.lowercased()),
        url.deletingPathExtension().lastPathComponent == id,
        url.deletingLastPathComponent().lastPathComponent == String(id.prefix(2)),
        url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Assets",
        let before = fingerprint
      else { throw ReaderError.invalid }
      let bytes = try ReaderPrivacy.data(url, maxBytes: 10_000_000)
      guard !bytes.isEmpty else { throw ReaderError.unavailable }
      if url.pathExtension.lowercased() == "amr" {
        guard bytes.starts(with: Data("#!AMR\n".utf8)) else { throw ReaderError.invalid }
      } else {
        guard bytes.count > 12, bytes[4..<8] == Data("ftyp".utf8) else { throw ReaderError.invalid }
      }
      let asset = AVURLAsset(
        url: url,
        options: [
          AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
      let tracks = try await asset.load(.tracks)
      let seconds = try await asset.load(.duration).seconds
      guard tracks.count == 1, tracks[0].mediaType == .audio, seconds.isFinite, seconds > 0,
        seconds <= 600, abs(seconds - duration) <= 3, fingerprint == before
      else { throw ReaderError.invalid }
      return bytes
    }

    /// Check the asset metadata at the time of setup without opening or playing the recording.
    public var hasLocalAudioFile: Bool { fingerprint != nil }

    var fingerprint: String? {
      guard let url = audioURL, let info = try? ReaderPrivacy.regularFile(url),
        info.st_size > 0, info.st_size <= 10_000_000
      else { return nil }
      return ReaderPrivacy.key(
        id, String(date.timeIntervalSinceReferenceDate), String(duration), String(info.st_dev),
        String(info.st_ino), String(info.st_size), String(info.st_mtimespec.tv_sec),
        String(info.st_mtimespec.tv_nsec), String(info.st_ctimespec.tv_sec),
        String(info.st_ctimespec.tv_nsec))
    }
  }

  /// Decodes only the root and text fields. Never load classes named by arbitrary source data.
  final class VoicemailAppleText: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let words: String

    required init?(coder: NSCoder) {
      let keys = ["text", "transcriptionString"].filter { coder.containsValue(forKey: $0) }
      guard keys.count == 1,
        let value = coder.decodeObject(of: [NSString.self, NSArray.self], forKey: keys[0])
      else { return nil }
      if let string = value as? String {
        words = string
      } else if let array = value as? [String], array.count <= 4096 {
        guard array.reduce(0, { $0 + $1.utf8.count }) <= 262144 else { return nil }
        words = array.joined(separator: " ")
      } else {
        return nil
      }
    }
    func encode(with coder: NSCoder) { coder.encode(words, forKey: "text") }

    static func decode(_ data: Data) -> String? {
      guard !data.isEmpty, data.count <= 262144,
        let archive = try? NSKeyedUnarchiver(forReadingFrom: data)
      else { return nil }
      archive.requiresSecureCoding = true
      archive.decodingFailurePolicy = .setErrorAndReturn
      defer { archive.finishDecoding() }
      for name in ["TUCaption", "VMVoicemailTranscript"] {
        archive.setClass(VoicemailAppleText.self, forClassName: name)
      }
      guard
        let decoded = archive.decodeObject(
          of: [NSArray.self, VoicemailAppleText.self], forKey: NSKeyedArchiveRootObjectKey),
        archive.error == nil
      else { return nil }
      let parts =
        (decoded as? [VoicemailAppleText]) ?? (decoded as? VoicemailAppleText).map { [$0] } ?? []
      guard !parts.isEmpty, parts.count <= 4096 else { return nil }
      var result = ""
      for part in parts {
        guard result.utf8.count + part.words.utf8.count <= 262144 else { return nil }
        if !result.isEmpty { result += " " }
        result += part.words
      }
      result = result.trimmingCharacters(in: .whitespacesAndNewlines)
      return result.rangeOfCharacter(from: .alphanumerics) == nil ? nil : result
    }
  }

  public struct VoicemailSource: Sendable {
    public static var live: Self {
      let home = FileManager.default.homeDirectoryForCurrentUser
      return Self(
        database: home.appendingPathComponent(
          "Library/Group Containers/group.com.apple.FaceTime/com.apple.facetimemessagestored/Data Store/FaceTimeMessageStore-local.sqlitedb"
        ), requiresPhoneApp: true)
    }
    public let database: URL
    let requiresPhoneApp: Bool
    init(database: URL, requiresPhoneApp: Bool = false) {
      self.database = database
      self.requiresPhoneApp = requiresPhoneApp
    }

    private func open() throws -> ReadOnlyStore {
      if requiresPhoneApp {
        guard #available(macOS 26, *),
          ProcessInfo.processInfo.operatingSystemVersion.majorVersion <= 27
        else { throw ReaderError.unsupported }
      }
      let db = try ReadOnlyStore(database)
      try db.require(
        "ZSTOREDMESSAGE",
        columns: [
          "Z_PK", "ZDATECREATED", "ZDURATION", "ZFILETYPE", "ZRECORDUUID", "ZCALLUUID",
          "ZTRANSCRIPT",
          "ZPROVIDER", "ZMESSAGETYPE", "ZMAILBOXTYPE", "ZDATEDELETED", "ZISSENSITIVE", "ZFROM",
        ])
      let columns = try db.columns("ZSTOREDMESSAGE")
      let protected = [
        "JUNK", "LOCK", "CRYPT", "DELET", "TRASH", "HIDDEN", "HIDE", "RESTRICT", "EXPIR",
        "PRIVATE", "PROTECT", "SENSITIVE", "REDACT", "VISIB", "SECUR",
      ]
      // The recording ID is also the audio filename. Verify uniqueness against
      // the entire store, including deleted or sensitive rows, via an indexed seek.
      let primary = try db.rows(
        "SELECT name,type FROM pragma_table_info('ZSTOREDMESSAGE') WHERE pk>0 LIMIT 2")
      guard primary.count == 1, primary.first?.string("name") == "Z_PK",
        primary.first?.string("type")?.uppercased() == "INTEGER",
        try db.hasIndex("ZSTOREDMESSAGE", prefix: ["ZRECORDUUID"]),
        !columns.contains(where: { name in
          name != "ZDATEDELETED" && name != "ZISSENSITIVE"
            && protected.contains(where: { name.contains($0) })
        })
      else { throw ReaderError.unsupported }
      return db
    }

    private static let eligible = """
      ZPROVIDER = 'com.apple.coretelephony' AND ZMESSAGETYPE = 0 AND ZMAILBOXTYPE = 0
      AND ZDATEDELETED IS NULL AND ZISSENSITIVE = 0
      AND typeof(ZRECORDUUID) = 'blob' AND length(ZRECORDUUID) = 16
      AND ZDURATION > 0 AND ZDURATION <= 600 AND ZDATECREATED > 0
      AND lower(ZFILETYPE) IN ('amr', 'm4a', 'mov')
      AND NOT EXISTS (
        SELECT 1 FROM ZSTOREDMESSAGE twin
        WHERE twin.ZRECORDUUID = ZSTOREDMESSAGE.ZRECORDUUID AND twin.Z_PK <> ZSTOREDMESSAGE.Z_PK
      )
      """
    private static let projection = """
      Z_PK, ZRECORDUUID, ZDATECREATED, ZDURATION, ZFILETYPE, substr(ZFROM, 1, 128) AS caller,
      CASE WHEN (\(Self.eligible)) AND length(ZTRANSCRIPT) <= 262144 THEN ZTRANSCRIPT END AS transcript
      """

    private func message(_ row: ReaderRow) -> LocalVoicemail? {
      guard let id = Self.uuid(row.data("ZRECORDUUID")),
        let seconds = row.double("ZDATECREATED"), seconds.isFinite, seconds > 0,
        let duration = row.double("ZDURATION"), duration > 0, duration <= 600,
        let ext = row.string("ZFILETYPE"), ["amr", "m4a", "mov"].contains(ext.lowercased())
      else { return nil }
      let date = Date(timeIntervalSinceReferenceDate: seconds)
      guard date <= Date().addingTimeInterval(300) else { return nil }
      let file = database.deletingLastPathComponent().appendingPathComponent(
        "Assets/\(id.prefix(2))/\(id).\(ext)")
      let digits = row.string("caller")?.filter(\.isNumber) ?? ""
      return LocalVoicemail(
        id: id, date: date, duration: duration,
        caller: digits.count >= 7 ? "•••\(digits.suffix(4))" : nil,
        appleText: row.data("transcript").flatMap(VoicemailAppleText.decode),
        audioURL: FileManager.default.isReadableFile(atPath: file.path) ? file : nil)
    }

    public func page(cursor: Int64?) throws -> (items: [LocalVoicemail], next: Int64?) {
      let db = try open()
      let rows = try db.rows(
        """
        SELECT \(Self.projection), (\(Self.eligible)) AS eligible FROM ZSTOREDMESSAGE
        WHERE Z_PK < ? ORDER BY Z_PK DESC LIMIT 25
        """, [.int(cursor ?? Int64.max)])
      let items = rows.filter { $0.int("eligible") == 1 }.compactMap(message)
      return (items, rows.count == 25 ? rows.last?.int("Z_PK") : nil)
    }

    // Only the Gmail batch boundary needs lookahead. The transcription worker
    // independently verifies a complete, stable pass before deleting cached text.
    func hasRows(before cursor: Int64) throws -> Bool {
      let db = try open()
      return try !db.rows(
        "SELECT Z_PK FROM ZSTOREDMESSAGE WHERE Z_PK < ? ORDER BY Z_PK DESC LIMIT 1",
        [.int(cursor)]
      ).isEmpty
    }

    public func entry(id: String) throws -> LocalVoicemail? { try entry("ZRECORDUUID", id) }
    public func entry(callID: String) throws -> LocalVoicemail? { try entry("ZCALLUUID", callID) }

    private func entry(_ column: String, _ value: String) throws -> LocalVoicemail? {
      guard let key = Self.bytes(value) else { return nil }
      let db = try open()
      guard try column == "ZRECORDUUID" || db.hasIndex("ZSTOREDMESSAGE", prefix: [column]) else {
        throw ReaderError.unsupported
      }
      let rows = try db.rows(
        """
        SELECT \(Self.projection), (\(Self.eligible)) AS eligible FROM ZSTOREDMESSAGE
        WHERE \(column) = ? LIMIT 2
        """, [.blob(key)])
      guard rows.count == 1, rows[0].int("eligible") == 1 else { return nil }
      return message(rows[0])
    }

    func identities(callIDs: [String]) throws -> [String: String] {
      let keys = Set(callIDs.compactMap(Self.bytes))
      guard !keys.isEmpty, keys.count <= 25 else { return [:] }
      let db = try open()
      guard try db.hasIndex("ZSTOREDMESSAGE", prefix: ["ZCALLUUID"]) else {
        throw ReaderError.unsupported
      }
      let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
      let rows = try db.rows(
        """
        SELECT ZCALLUUID, ZRECORDUUID FROM ZSTOREDMESSAGE WHERE ZCALLUUID IN (\(placeholders))
        GROUP BY ZCALLUUID HAVING count(*) = 1 AND (\(Self.eligible))
        """, keys.map { .blob($0) })
      var result: [String: String] = [:]
      for row in rows {
        if let key = Self.uuid(row.data("ZCALLUUID")),
          let value = Self.uuid(row.data("ZRECORDUUID"))
        {
          result[key] = value
        }
      }
      return result
    }

    private static func bytes(_ value: String) -> Data? {
      guard var id = UUID(uuidString: value)?.uuid else { return nil }
      return withUnsafeBytes(of: &id) { Data($0) }
    }

    private static func uuid(_ data: Data?) -> String? {
      guard let data, data.count == 16, data.contains(where: { $0 != 0 }) else { return nil }
      return UUID(uuid: data.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }).uuidString
    }
  }
#endif
