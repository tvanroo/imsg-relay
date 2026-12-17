#if os(macOS)
  import CryptoKit
  import Foundation
  import Testing

  @testable import RelayReadModel

  private final class ModelFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      guard let url = request.url, url.host == "huggingface.co", url.scheme == "https" else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      let prefix =
        url.path.contains(".mlmodelc/")
        ? "/argmaxinc/whisperkit-coreml/resolve/\(ModelIntegrityTests.revision)/\(ModelIntegrityTests.name)/"
        : "/openai/whisper-large-v3/resolve/\(ModelIntegrityTests.tokenizer)/"
      guard url.path.hasPrefix(prefix) else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      let bytes = Data(url.path.dropFirst(prefix.count).utf8)
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Length": String(bytes.count)])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: bytes)
      client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
  }

  struct ModelIntegrityTests {
    static let revision = String(repeating: "a", count: 40)
    static let tokenizer = String(repeating: "b", count: 40)
    static let name = "openai_whisper-large-v3_947MB"
    private let required =
      ["AudioEncoder", "TextDecoder", "MelSpectrogram"].flatMap { module in
        ["coremldata.bin", "model.mil", "weights/weight.bin", "metadata.json"].map {
          "\(module).mlmodelc/\($0)"
        }
      } + ["tokenizer.json", "tokenizer_config.json"]

    private func model(_ paths: [String], bad: String? = nil) -> VoicemailModel {
      VoicemailModel(
        name: Self.name, revision: Self.revision, tokenizerRevision: Self.tokenizer,
        files: paths.map { path in
          let data = Data(path.utf8)
          let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
          return .init(
            path: path, sha256: path == bad ? String(repeating: "0", count: 64) : hash,
            bytes: data.count)
        })
    }

    @Test func incompleteModulesFailBeforeAnyTransfer() throws {
      try model(required).validate()
      for path in required {
        #expect(throws: ReaderError.self) { try model(required.filter { $0 != path }).validate() }
      }
      for extra in [
        "TextDecoder.mlmodelc/MODEL.mil", "AudioEncoder.mlmodelc/model.mil.partial",
        "MelSpectrogram.mlmodelc/tokenizer.json", "tokenizer.json",
      ] {
        #expect(throws: ReaderError.self) { try model(required + [extra]).validate() }
      }
    }

    @Test func progressAndDeferredEngineLoadCannotReplaceVerifiedFiles() async throws {
      let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [ModelFixtureProtocol.self]
      let valid = model(required)
      let first = root.appendingPathComponent(required[0])
      let changed = Data(repeating: 7, count: required[0].utf8.count)
      let bundle = try await valid.verifiedDirectory(
        at: root, download: true, configuration: config
      ) { _ in }
      await #expect(throws: ReaderError.self) {
        _ = try await valid.verifiedDirectory(at: root, download: false, configuration: config) {
          bytes in
          if bytes == valid.byteCount { try? changed.write(to: first, options: .atomic) }
        }
      }
      #expect(try Data(contentsOf: first) == changed)
      #expect(throws: ReaderError.self) { _ = try bundle.checkedURL() }
    }

    @Test func rejectsUnverifiedSideFilesAndLinkedModels() async throws {
      let fm = FileManager.default
      let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
        UUID().uuidString)
      defer { try? fm.removeItem(at: root) }
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [ModelFixtureProtocol.self]
      let valid = model(required)
      let bundle = try await valid.verifiedDirectory(
        at: root, download: true, configuration: config
      ) { _ in }
      let extra = root.appendingPathComponent("alternate")
      try Data([1]).write(to: extra)
      #expect(throws: ReaderError.self) { _ = try bundle.checkedURL() }
      try fm.removeItem(at: extra)
      try fm.createSymbolicLink(
        at: extra, withDestinationURL: root.appendingPathComponent("tokenizer.json"))
      #expect(throws: ReaderError.self) { _ = try bundle.checkedURL() }
      try fm.removeItem(at: extra)
      let target = root.appendingPathComponent("tokenizer.json")
      try fm.linkItem(at: target, to: extra)
      await #expect(throws: ReaderError.self) {
        _ = try await valid.verifiedDirectory(at: root, download: false, configuration: config) {
          _ in
        }
      }
    }

    @Test func verifiesPinnedSourcesAndRecoversInterruptedDownloads() async throws {
      let fm = FileManager.default
      let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
        UUID().uuidString)
      defer { try? fm.removeItem(at: root) }
      let valid = model(required + ["special_tokens_map.json", "config.json"])
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [ModelFixtureProtocol.self]
      let tokenizer = root.appendingPathComponent("tokenizer.json")
      let bad = model(required, bad: "tokenizer.json")
      await #expect(throws: ReaderError.self) {
        _ = try await bad.verifiedDirectory(at: root, download: true, configuration: config) { _ in
        }
      }
      #expect(!fm.fileExists(atPath: tokenizer.path))
      #expect(!fm.fileExists(atPath: tokenizer.appendingPathExtension("partial").path))
      let resolved = try await valid.verifiedDirectory(
        at: root, download: true, configuration: config
      ) { _ in }
      #expect(try resolved.checkedURL().path == root.path)
      #expect(try Data(contentsOf: tokenizer) == Data("tokenizer.json".utf8))
      let cached = try await valid.verifiedDirectory(
        at: root, download: false, configuration: config
      ) { _ in }
      #expect(try cached.checkedURL().path == root.path)
      try Data(repeating: 0, count: "tokenizer.json".utf8.count).write(to: tokenizer)
      await #expect(throws: ReaderError.self) {
        _ = try await valid.verifiedDirectory(at: root, download: false, configuration: config) {
          _ in
        }
      }
      _ = try await valid.verifiedDirectory(at: root, download: true, configuration: config) { _ in
      }
      let partial = tokenizer.appendingPathExtension("partial")
      try fm.createDirectory(at: partial, withIntermediateDirectories: false)
      try Data([1]).write(to: partial.appendingPathComponent("keep"))
      try fm.removeItem(at: tokenizer)
      await #expect(throws: ReaderError.self) {
        _ = try await valid.verifiedDirectory(at: root, download: true, configuration: config) {
          _ in
        }
      }
      #expect(fm.fileExists(atPath: partial.appendingPathComponent("keep").path))
    }
  }
#endif
