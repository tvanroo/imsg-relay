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
      let required = ["coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin"]
      let optional = ["analytics/coremldata.bin"]
      var allowed: Set<String> = [
        "tokenizer.json", "tokenizer_config.json", "config.json", "special_tokens_map.json",
      ]
      for module in modules {
        guard required.allSatisfy({ paths.contains(module + $0) }) else {
          throw ReaderError.invalid
        }
        allowed.formUnion((required + optional).map { module + $0 })
      }
      for file in files {
        guard allowed.contains(file.path), file.bytes > 0, file.bytes <= 1_000_000_000,
          file.sha256.utf8.count == 64,
          file.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase })
        else { throw ReaderError.invalid }
      }
      guard byteCount > 0, byteCount <= 1_000_000_000 else { throw ReaderError.tooLarge }
    }

    private var directory: URL {
      RelayCorePaths.appSupportDirectory.appendingPathComponent("VoicemailModels/\(identifier)")
    }

    /// Capture identity before yielding to progress callbacks. Recheck before a
    /// deferred model load without rehashing hundreds of MB for every voicemail.
    public struct VerifiedBundle: Sendable {
      fileprivate let model: VoicemailModel
      fileprivate let root: URL
      fileprivate let stamps: [String: String]

      public func checkedURL() throws -> URL {
        try Task.checkCancellation()
        try model.verifyContents(in: root)
        for file in model.files {
          let target = root.appendingPathComponent(file.path)
          guard try model.stamp(target) == stamps[file.path] else { throw ReaderError.invalid }
        }
        return root
      }
    }

    private func stamp(_ url: URL) throws -> String {
      guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
        throw ReaderError.denied
      }
      let info = try ReaderPrivacy.regularFile(url)
      let m = info.st_mtimespec
      let c = info.st_ctimespec
      return
        "\(info.st_dev):\(info.st_ino):\(info.st_size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec)"
    }

    public func verifiedDirectory(download: Bool, progress: @Sendable (Int) async -> Void)
      async throws -> URL
    {
      try await prepareBundle(download: download, progress: progress).checkedURL()
    }

    public func prepareBundle(download: Bool, progress: @Sendable (Int) async -> Void)
      async throws -> VerifiedBundle
    {
      try await verifiedDirectory(
        at: directory, download: download, configuration: .ephemeral, progress: progress)
    }

    func verifiedDirectory(
      at directory: URL, download: Bool, configuration config: URLSessionConfiguration,
      progress: @Sendable (Int) async -> Void
    ) async throws -> VerifiedBundle {
      try validate()
      var root = directory
      let fm = FileManager.default
      guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().path else {
        throw ReaderError.denied
      }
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
      var stamps: [String: String] = [:]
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
          try removeInterruptedFile(partial)
          guard
            fm.createFile(
              atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
          else {
            throw ReaderError.unavailable
          }
          defer { try? removeInterruptedFile(partial) }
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
          try Task.checkCancellation()
          // A retry may replace a damaged regular file, never a directory or link.
          if fm.fileExists(atPath: target.path) {
            guard try isRegular(target) else { throw ReaderError.denied }
            _ = try fm.replaceItemAt(target, withItemAt: partial)
          } else {
            try fm.moveItem(at: partial, to: target)
          }
        }
        stamps[file.path] = try stamp(target)
        completed += file.bytes
        await progress(completed)
      }
      let bundle = VerifiedBundle(model: self, root: root, stamps: stamps)
      _ = try bundle.checkedURL()
      return bundle
    }

    private func isRegular(_ url: URL) throws -> Bool {
      let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      return flags.isRegularFile == true && flags.isSymbolicLink == false
    }

    private func removeInterruptedFile(_ url: URL) throws {
      let fm = FileManager.default
      guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
        throw ReaderError.denied
      }
      if fm.fileExists(atPath: url.path) {
        guard try isRegular(url) else { throw ReaderError.denied }
        try fm.removeItem(at: url)
      }
    }

    private func verifyContents(in root: URL) throws {
      let fm = FileManager.default
      // Reject extra files, including alternate tokenizer search paths and unverified modules.
      // Foundation may enumerate /var via /private/var on macOS.
      let expected = Set(
        files.map { root.appendingPathComponent($0.path).standardizedFileURL.path })
      guard
        let contents = fm.enumerator(
          at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey])
      else {
        throw ReaderError.unavailable
      }
      var remaining = expected
      for case let url as URL in contents {
        let flags = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard flags.isSymbolicLink == false else { throw ReaderError.invalid }
        if flags.isDirectory != true {
          guard remaining.remove(url.standardizedFileURL.path) != nil, try isRegular(url) else {
            throw ReaderError.invalid
          }
        }
      }
      guard remaining.isEmpty else { throw ReaderError.invalid }
    }

    private func verified(_ url: URL, file: File) throws -> Bool {
      guard FileManager.default.fileExists(atPath: url.path) else { return false }
      let info = try url.resourceValues(forKeys: [
        .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
      ])
      guard info.isRegularFile == true, info.isSymbolicLink == false, info.fileSize == file.bytes
      else { return false }
      let before = try stamp(url)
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
      guard try stamp(url) == before else { throw ReaderError.invalid }
      return count == file.bytes
        && hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }
  }
#endif
