#if os(macOS)
  import CryptoKit
  import Foundation
  import RelayCore

  /// Bundled with the reviewed, signed app only after both candidates have been calibrated.
  /// No dynamic model discovery, repository branches, or user-provided endpoints.
  public struct VoicemailModel: Decodable, Sendable {
    struct File: Decodable, Sendable {
      let path: String
      let sha256: String
      let bytes: Int
    }
    public let name: String
    let revision: String
    let tokenizerRevision: String
    let files: [File]
    public var identifier: String { "\(name)-\(revision)-\(tokenizerRevision)" }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }

    public static func approved() throws -> Self {
      guard let url = Bundle.main.url(forResource: "VoicemailModel", withExtension: "json") else {
        throw ReaderError.unavailable
      }
      let model = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
      try model.validate()
      return model
    }

    func validate() throws {
      let names = ["openai_whisper-large-v3-v20240930_626MB", "openai_whisper-large-v3_947MB"]
      let paths = Set(files.map(\.path))
      guard names.contains(name), revision.count == 40, revision.allSatisfy(\.isHexDigit),
        tokenizerRevision.count == 40, tokenizerRevision.allSatisfy(\.isHexDigit),
        files.count <= 200, files.count == paths.count,
        paths.contains("tokenizer.json"), paths.contains("tokenizer_config.json")
      else { throw ReaderError.invalid }
      let modules = ["AudioEncoder.mlmodelc/", "TextDecoder.mlmodelc/", "MelSpectrogram.mlmodelc/"]
      for module in modules where !paths.contains(where: { $0.hasPrefix(module) }) {
        throw ReaderError.invalid
      }
      for file in files {
        guard file.bytes >= 0, file.bytes <= 1_000_000_000, file.sha256.count == 64,
          file.sha256.allSatisfy(\.isHexDigit), file.path.utf8.count < 256,
          file.path.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) }
          ),
          !file.path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
            $0.isEmpty || $0.hasPrefix(".")
          }),
          modules.contains(where: { file.path.hasPrefix($0) })
            || [
              "tokenizer.json", "tokenizer_config.json", "config.json", "special_tokens_map.json",
            ].contains(file.path)
        else { throw ReaderError.invalid }
      }
      guard byteCount > 0, byteCount <= 1_000_000_000 else { throw ReaderError.tooLarge }
    }

    private var directory: URL {
      RelayCorePaths.appSupportDirectory.appendingPathComponent("VoicemailModels/\(identifier)")
    }

    public func verifiedDirectory(download: Bool, progress: @Sendable (Int) async -> Void)
      async throws -> URL
    {
      try validate()
      var root = directory
      let fm = FileManager.default
      if download {
        try fm.createDirectory(
          at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
      }
      guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().path else {
        throw ReaderError.denied
      }
      var completed = 0
      let config = URLSessionConfiguration.ephemeral
      config.httpCookieStorage = nil
      config.urlCredentialStorage = nil
      config.urlCache = nil
      let session = URLSession(configuration: config)
      defer { session.invalidateAndCancel() }
      for file in files {
        try Task.checkCancellation()
        let target = root.appendingPathComponent(file.path)
        guard target.standardizedFileURL.path == target.resolvingSymlinksInPath().path else {
          throw ReaderError.denied
        }
        if try !verified(target, file: file) {
          guard download else { throw ReaderError.unavailable }
          let tokenizer = !file.path.contains("/")
          let prefix =
            tokenizer
            ? "openai/whisper-large-v3/resolve/\(tokenizerRevision)"
            : "argmaxinc/whisperkit-coreml/resolve/\(revision)/\(name)"
          guard let url = URL(string: "https://huggingface.co/\(prefix)/\(file.path)") else {
            throw ReaderError.invalid
          }
          try fm.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          let (bytes, response) = try await session.bytes(from: url)
          guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            http.url?.scheme == "https",
            http.expectedContentLength == -1 || http.expectedContentLength == Int64(file.bytes)
          else { throw ReaderError.invalid }
          let partial = target.appendingPathExtension("partial")
          if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
          guard
            fm.createFile(
              atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
          else {
            throw ReaderError.unavailable
          }
          defer { try? fm.removeItem(at: partial) }
          let out = try FileHandle(forWritingTo: partial)
          defer { try? out.close() }
          var buffer = Data()
          var received = 0
          for try await byte in bytes {
            received += 1
            guard received <= file.bytes else { throw ReaderError.tooLarge }
            buffer.append(byte)
            if buffer.count == 256 * 1024 {
              try Task.checkCancellation()
              try out.write(contentsOf: buffer)
              buffer.removeAll(keepingCapacity: true)
              await progress(completed + received)
            }
          }
          try out.write(contentsOf: buffer)
          try out.synchronize()
          guard try verified(partial, file: file) else { throw ReaderError.invalid }
          if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
          try fm.moveItem(at: partial, to: target)
        }
        completed += file.bytes
        await progress(completed)
      }
      try verifyContents(in: root)
      return root
    }

    private func verifyContents(in root: URL) throws {
      let fm = FileManager.default
      // Reject extra files, including alternate tokenizer search paths and unverified modules.
      let expected = Set(files.map { root.appendingPathComponent($0.path).path })
      guard
        let contents = fm.enumerator(
          at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey])
      else {
        throw ReaderError.unavailable
      }
      for case let url as URL in contents {
        let flags = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard flags.isSymbolicLink == false,
          flags.isDirectory == true || expected.contains(url.path)
        else { throw ReaderError.invalid }
      }
    }

    private func verified(_ url: URL, file: File) throws -> Bool {
      guard FileManager.default.fileExists(atPath: url.path) else { return false }
      let info = try url.resourceValues(forKeys: [
        .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
      ])
      guard info.isRegularFile == true, info.isSymbolicLink == false, info.fileSize == file.bytes
      else { return false }
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var hash = SHA256()
      var count = 0
      while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
        try Task.checkCancellation()
        count += data.count
        guard count <= file.bytes else { return false }
        hash.update(data: data)
      }
      return count == file.bytes
        && hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }
  }
#endif
