import CryptoKit
import Foundation

#if os(macOS)
  import Darwin
#else
  import Glibc
#endif

enum ReaderPrivacy {
  // Reject the entire field before matching. Masking just the matched range can
  // preserve an adjoining secret or turn it into an oracle for a search query.
  private static let patterns = [
    #"\b(?:otp|2fa|mfa|totp|pass[-_ ]?(?:word|code|phrase)|one[-_ ]?time|magic[-_ ]?link"#
      + #"|bearer|credentials?|(?:verification|security|authentication|auth|login"#
      + #"|sign[-_ ]?in|pin|backup)[-_ ]?codes?|recovery[-_ ]?(?:codes?|phrases?|keys?)"#
      + #"|reset[-_ ]?link|do not share|don't share|never share)\b"#,
    #"\b(?:api[-_ ]?key|auth(?:orization)?|password|pwd|token"#
      + #"|(?:access|refresh|session|identity|id)[-_ ]?token"#
      + #"|(?:client[-_ ]?)?secret|session(?:id)?|code|pin)['"]?\s*(?:is\b|[:=]|#|\d)"#,
    #"(?:\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|ASIA|eyJ)[\w./+=-]{8,}|-----BEGIN [^\n]{0,48}PRIVATE KEY)"#,
    #"(?:https?://|www\.)[^\s<>]{0,2048}(?:[?&#@=]|/(?:auth|oauth|login"#
      + #"|sign[-_]?in|verify|reset|activate|token|recovery|magic|invite|sso)|/[a-z0-9_-]{24,})"#,
    #"\b(?:otpauth|ssh|ftp|sftp|smtp|mysql|postgres(?:ql)?|mongodb|redis)://"#,
    #"(?:^|[^\p{L}\p{N}])\d{5,8}(?:$|[^\p{L}\p{N}])"#,
    #"^\d{4}$|\b\d{3}[- ]\d{3}\b"#,
  ]
  private static let sensitive = patterns.compactMap {
    try? NSRegularExpression(pattern: $0, options: .caseInsensitive)
  }

  static func clean(_ text: String) -> String {
    guard !text.isEmpty, text.utf8.count <= 2 * 1024 * 1024, sensitive.count == patterns.count
    else {
      return ""
    }
    var normalized = String.UnicodeScalarView()
    for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
      switch scalar.properties.generalCategory {
      case .format, .control:
        if scalar == "\n" || scalar == "\r" || scalar == "\t" {
          normalized.append(scalar)
        }
      default: normalized.append(scalar)
      }
    }
    let value = String(normalized).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return "" }
    var candidate = value
    for depth in 0...2 {
      let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
      if sensitive.contains(where: { $0.firstMatch(in: candidate, range: range) != nil }) {
        return ""
      }
      guard candidate.contains("%"), let decoded = candidate.removingPercentEncoding,
        decoded != candidate
      else { break }
      guard depth < 2 else { return "" }
      candidate = decoded
    }
    return value
  }

  static func key(_ parts: String...) -> String {
    var hash = SHA256()
    for part in parts {
      hash.update(data: Data("\(part.utf8.count):".utf8))
      hash.update(data: Data(part.utf8))
    }
    let digits = Array("0123456789abcdef".utf8)
    var encoded = [UInt8]()
    encoded.reserveCapacity(64)
    for byte in hash.finalize() {
      encoded.append(digits[Int(byte >> 4)])
      encoded.append(digits[Int(byte & 15)])
    }
    return String(decoding: encoded, as: UTF8.self)
  }

  static func status(_ urls: [URL]) -> TCCAuthorizationStatus {
    var denied = false
    for url in urls where url.isFileURL {
      do {
        _ = try metadata(url)
      } catch ReaderError.unavailable {
        continue
      } catch {
        denied = true
        continue
      }
      if access(url.path, R_OK) == 0 { return .authorized }
      denied = denied || errno == EPERM || errno == EACCES
    }
    return denied ? .denied : .notDetermined
  }

  private static func metadata(_ url: URL) throws -> stat {
    guard url.isFileURL, !url.path.utf8.contains(0) else { throw ReaderError.invalid }
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      throw errno == ENOENT ? ReaderError.unavailable : ReaderError.denied
    }
    #if os(macOS)
      guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw ReaderError.denied }
    #endif
    guard info.st_mode & S_IFMT != S_IFLNK else { throw ReaderError.denied }
    return info
  }

  /// The WAL changes without updating the database's modification date.
  /// The shared-memory lock table, in contrast, changes even on reads.
  static func snapshot(_ urls: [URL]) throws -> String {
    var parts: [String] = []
    for url in urls {
      for file in [url, URL(fileURLWithPath: url.path + "-wal")] {
        let info: stat
        do {
          info = try metadata(file)
        } catch ReaderError.unavailable where file != url {
          parts.append("-")
          continue
        }
        parts.append(version(info))
      }
    }
    return key(parts.joined(separator: ":"))
  }

  static func fileVersion(_ url: URL) throws -> String {
    version(try regularFile(url))
  }

  private static func version(_ info: stat) -> String {
    #if os(macOS)
      let time = info.st_mtimespec
    #else
      let time = info.st_mtim
    #endif
    return "\(info.st_dev),\(info.st_ino),\(info.st_size),\(time.tv_sec),\(time.tv_nsec)"
  }

  static func regularFile(_ url: URL) throws -> stat {
    let info = try metadata(url)
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
      throw ReaderError.denied
    }
    return info
  }

  static func data(_ url: URL, maxBytes: Int) throws -> Data {
    let info = try regularFile(url)
    guard maxBytes > 0, info.st_size >= 0, info.st_size <= maxBytes else {
      throw ReaderError.tooLarge
    }
    #if os(macOS)
      let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
    #else
      let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    #endif
    let descriptor = open(url.path, flags)
    guard descriptor >= 0 else { throw ReaderError.denied }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev,
      opened.st_ino == info.st_ino, opened.st_size == info.st_size
    else { throw ReaderError.denied }
    guard info.st_size > 0 else { return Data() }
    let contents: Data
    do {
      contents = try file.read(upToCount: Int(info.st_size)) ?? Data()
    } catch {
      throw ReaderError.unavailable
    }
    let current = try regularFile(url)
    guard contents.count == info.st_size, current.st_ino == info.st_ino,
      current.st_dev == info.st_dev, current.st_size == info.st_size
    else { throw ReaderError.invalid }
    #if os(macOS)
      guard info.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec,
        info.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec
      else { throw ReaderError.busy }
    #endif
    return contents
  }
}
