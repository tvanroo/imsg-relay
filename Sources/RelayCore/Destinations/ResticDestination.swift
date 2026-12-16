import Foundation

public struct CommandOutputData: Sendable {
  public let terminationStatus: Int32
  public let stdout: Data
  public let stderr: Data

  public init(terminationStatus: Int32, stdout: Data = Data(), stderr: Data = Data()) {
    self.terminationStatus = terminationStatus
    self.stdout = stdout
    self.stderr = stderr
  }
}

public protocol CommandExecuting: Sendable {
  func run(executablePath: String, arguments: [String], environment: [String: String]) async throws
    -> CommandOutputData
}

public struct ProcessCommandExecutor: CommandExecuting {
  public init() {}

  public func run(
    executablePath: String,
    arguments: [String],
    environment: [String: String]
  ) async throws -> CommandOutputData {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    var mergedEnv = ProcessInfo.processInfo.environment
    for (k, v) in environment {
      mergedEnv[k] = v
    }
    process.environment = mergedEnv

    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe

    try process.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return CommandOutputData(
      terminationStatus: process.terminationStatus, stdout: outData, stderr: errData)
  }
}

public protocol ResticPasswordProviding: Sendable {
  func loadPassword(account: String) throws -> String
}

public struct KeychainResticPasswordProvider: ResticPasswordProviding {
  public let service: String

  public init(service: String = RelayCorePaths.destinationsKeychainService) {
    self.service = service
  }

  public func loadPassword(account: String) throws -> String {
    guard let data = try DestinationSecretStore(service: service).loadSecret(account: account),
      let pw = String(data: data, encoding: .utf8),
      !pw.isEmpty
    else {
      throw DestinationError.invalidConfiguration(
        "Missing Restic password in Keychain for service '\(service)', account '\(account)'."
      )
    }
    return pw
  }
}

public struct StaticResticPasswordProvider: ResticPasswordProviding {
  private let password: String

  public init(_ password: String) {
    self.password = password
  }

  public func loadPassword(account: String) throws -> String {
    password
  }
}

public final class ResticDestination: ArchiveDestination, @unchecked Sendable {
  private struct ResticSnapshot: Decodable {
    let id: String
    let shortID: String?
    let tags: [String]?

    private enum CodingKeys: String, CodingKey {
      case id
      case shortID = "short_id"
      case tags
    }
  }

  public let id: String
  public let name: String
  public let kind: DestinationKind = .restic
  public let repository: String
  public let binaryPath: String
  public let keychainAccount: String

  private let passwordProvider: any ResticPasswordProviding
  private let executor: any CommandExecuting

  public init(
    id: String,
    name: String,
    repository: String,
    binaryPath: String = "/opt/homebrew/bin/restic",
    keychainAccount: String = "",
    passwordProvider: any ResticPasswordProviding = KeychainResticPasswordProvider(),
    executor: any CommandExecuting = ProcessCommandExecutor()
  ) {
    self.id = id
    self.name = name
    self.repository = repository
    self.binaryPath = binaryPath
    self.keychainAccount = keychainAccount.isEmpty ? id : keychainAccount
    self.passwordProvider = passwordProvider
    self.executor = executor
  }

  private func childEnvironment() throws -> [String: String] {
    guard !repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw DestinationError.invalidConfiguration("Restic repository path cannot be empty.")
    }
    let password = try passwordProvider.loadPassword(account: keychainAccount)
    return [
      "RESTIC_REPOSITORY": repository,
      "RESTIC_PASSWORD": password,
    ]
  }

  public func checkHealth() async throws -> DestinationHealth {
    let env = try childEnvironment()
    let out = try await executor.run(
      executablePath: binaryPath,
      arguments: ["snapshots", "--latest", "1", "--json"],
      environment: env
    )
    guard out.terminationStatus == 0 else {
      throw DestinationError.commandFailed(
        "restic snapshots failed: \(String(decoding: out.stderr, as: UTF8.self))")
    }
    return DestinationHealth(
      isReachable: true,
      isWritable: true,
      filesystemType: "restic",
      detail: "Restic repository healthy: \(repository)"
    )
  }

  @discardableResult
  public func ensureArchiveIdentity() async throws -> ArchiveIdentity {
    _ = try await checkHealth()
    return ArchiveIdentity(generator: "Mac Relay (Restic)")
  }

  public func publishRevision(
    _ staged: StagedRevision,
    relativeAssetDir: String,
    intentID: String,
    journal: PublicationJournal?,
    faultInjector: FaultInjector?
  ) async throws -> PublishOutcome {
    if let faultInjector, await faultInjector.simulateSMBOffline {
      throw DestinationError.offline("Simulated offline for Restic \(name)")
    }
    let env = try childEnvironment()

    let existing = try await listSnapshots(assetDir: relativeAssetDir, env: env)
    if let match = existing.first(where: { snap in
      (snap.tags ?? []).contains("rev:\(staged.revisionName)")
    }) {
      if (match.tags ?? []).contains("fp:\(staged.fingerprint)") {
        return .alreadyPresentIdentical(revisionName: staged.revisionName)
      }
      return .conflict(
        existingPath: "restic:\(repository)#\(match.shortID ?? match.id)",
        reason:
          "Restic snapshot already exists for \(staged.revisionName) with different fingerprint"
      )
    }

    if let journal {
      try? journal.updateState(intentID: intentID, state: .uploading)
    }

    let out = try await executor.run(
      executablePath: binaryPath,
      arguments: [
        "backup",
        "--json",
        "--tag", "asset:\(staged.assetID)",
        "--tag", "dir:\(relativeAssetDir)",
        "--tag", "rev:\(staged.revisionName)",
        "--tag", "fp:\(staged.fingerprint)",
        staged.directoryURL.path,
      ],
      environment: env
    )
    guard out.terminationStatus == 0 else {
      throw DestinationError.commandFailed(
        "restic backup failed: \(String(decoding: out.stderr, as: UTF8.self))")
    }
    return .published(revisionName: staged.revisionName, verifiedAt: Date())
  }

  public func readLatestPointer(relativeAssetDir: String) async throws -> LatestPointer? {
    let env = try childEnvironment()
    let snaps = try await listSnapshots(assetDir: relativeAssetDir, env: env)
    guard let latest = snaps.last, let tags = latest.tags else { return nil }
    let assetID = tags.first { $0.hasPrefix("asset:") }.map { String($0.dropFirst(6)) } ?? ""
    let revName = tags.first { $0.hasPrefix("rev:") }.map { String($0.dropFirst(4)) } ?? ""
    let fp = tags.first { $0.hasPrefix("fp:") }.map { String($0.dropFirst(3)) } ?? ""
    let revNum = Int(revName.dropFirst(4).prefix(4)) ?? 1
    return LatestPointer(
      assetID: assetID,
      currentRevision: revName,
      revisionNumber: revNum,
      revisionFingerprint: fp,
      updatedAt: Date()
    )
  }

  public func verifyRevision(relativeAssetDir: String, revisionName: String) async throws
    -> RevisionVerificationResult
  {
    let env = try childEnvironment()
    let snaps = try await listSnapshots(assetDir: relativeAssetDir, env: env)
    guard let match = snaps.first(where: { ($0.tags ?? []).contains("rev:\(revisionName)") }) else {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "Snapshot for \(revisionName) not found in Restic repo")
    }
    let checkOut = try await executor.run(
      executablePath: binaryPath,
      arguments: ["check", "--read-data-subset=1%"],
      environment: env
    )
    guard checkOut.terminationStatus == 0 else {
      return RevisionVerificationResult(
        verified: false, mismatchReason: "restic check failed")
    }
    let fp = (match.tags ?? []).first { $0.hasPrefix("fp:") }.map { String($0.dropFirst(3)) }
    return RevisionVerificationResult(
      verified: true,
      revisionFingerprint: fp,
      verifiedFiles: ["manifest.json"],
      mismatchReason: nil
    )
  }

  public func listAssetDirectories() async throws -> [String] {
    let env = try childEnvironment()
    let snaps = try await listSnapshots(assetDir: nil, env: env)
    var dirs: Set<String> = []
    for snap in snaps {
      if let d = snap.tags?.first(where: { $0.hasPrefix("dir:") }) {
        dirs.insert(String(d.dropFirst(4)))
      }
    }
    return dirs.sorted()
  }

  public func restoreRevision(relativeAssetDir: String, revisionName: String, to localDir: URL)
    async throws
  {
    let env = try childEnvironment()
    let snaps = try await listSnapshots(assetDir: relativeAssetDir, env: env)
    guard let match = snaps.first(where: { ($0.tags ?? []).contains("rev:\(revisionName)") }) else {
      throw DestinationError.verificationFailed(
        "Missing Restic snapshot for \(relativeAssetDir)/\(revisionName)")
    }
    try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
    let out = try await executor.run(
      executablePath: binaryPath,
      arguments: ["restore", match.id, "--target", localDir.path],
      environment: env
    )
    guard out.terminationStatus == 0 else {
      throw DestinationError.commandFailed(
        "restic restore failed: \(String(decoding: out.stderr, as: UTF8.self))")
    }
  }

  public func cleanupTemp(relativeAssetDir: String, intentID: String) async {}

  private func listSnapshots(assetDir: String?, env: [String: String]) async throws
    -> [ResticSnapshot]
  {
    var args = ["snapshots", "--json"]
    if let assetDir {
      args.append(contentsOf: ["--tag", "dir:\(assetDir)"])
    }
    let out = try await executor.run(executablePath: binaryPath, arguments: args, environment: env)
    guard out.terminationStatus == 0 else {
      throw DestinationError.commandFailed(
        "restic snapshots failed: \(String(decoding: out.stderr, as: UTF8.self))")
    }
    if out.stdout.isEmpty { return [] }
    return (try? JSONDecoder().decode([ResticSnapshot].self, from: out.stdout)) ?? []
  }
}
