import Foundation
import RelayReadModel

struct MCPTimeoutError: Error {}

/// A task group waits for its slowest child on scope exit. Instead race a cancellable read
/// against a monotonic timer, close the result channel and discard late completions.
enum MCPRequestDeadline {
  static func run<T: Sendable>(
    until deadline: ContinuousClock.Instant,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw MCPTimeoutError() }
    let (stream, continuation) = AsyncStream<Result<T, Error>>.makeStream(
      bufferingPolicy: .bufferingOldest(1))
    let worker = Task {
      do {
        let checks = MCPReadBudget.checks ?? MCPAuthorizationChecks()
        let result = try await MCPReadBudget.$checks.withValue(checks) {
          try await MCPReadBudget.$deadline.withValue(deadline) {
            try Task.checkCancellation()
            return try await operation()
          }
        }
        continuation.yield(.success(result))
      } catch {
        continuation.yield(.failure(error))
      }
    }
    let timer = Task {
      do {
        try await Task.sleep(until: deadline, clock: .continuous)
        worker.cancel()
        continuation.yield(.failure(MCPTimeoutError()))
      } catch {}
    }
    defer {
      continuation.finish()
      timer.cancel()
      worker.cancel()
    }
    var iterator = stream.makeAsyncIterator()
    guard let result = await iterator.next() else { throw CancellationError() }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw MCPTimeoutError() }
    return try result.get()
  }
}
