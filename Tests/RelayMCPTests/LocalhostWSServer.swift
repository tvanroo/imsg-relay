import Foundation
import Network

@testable import RelayMCP

final class LocalhostWSServer: @unchecked Sendable {
  private let listener: NWListener
  private let connBox = LockBox<NWConnection?>(nil)
  let msgs = LockBox<[String]>([])
  init() throws {
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    ws.setSubprotocols([CloudTunnelClient.subprotocol])
    let params = NWParameters.tcp
    params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    self.listener = try NWListener(using: params, on: .any)
  }
  func start() async throws -> UInt16 {
    try await withCheckedThrowingContinuation { cont in
      let done = LockBox(false)
      listener.stateUpdateHandler = { [weak self] st in
        if case .ready = st, let p = self?.listener.port?.rawValue, done.claim() {
          cont.resume(returning: p)
        } else if case .failed(let e) = st, done.claim() {
          cont.resume(throwing: e)
        }
      }
      listener.newConnectionHandler = { [weak self] conn in
        self?.connBox.update { $0 = conn }
        conn.start(queue: .global())
        self?.readLoop(conn)
      }
      listener.start(queue: .global())
    }
  }
  func sendText(_ t: String) {
    let ctx = NWConnection.ContentContext(
      identifier: "ws", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    connBox.get()?.send(
      content: Data(t.utf8), contentContext: ctx, isComplete: true, completion: .idempotent)
  }
  func stop() {
    connBox.get()?.cancel()
    listener.cancel()
  }
  private func readLoop(_ c: NWConnection) {
    c.receiveMessage { [weak self] data, _, _, err in
      guard let self, err == nil else { return }
      if let data, let s = String(data: data, encoding: .utf8) { self.msgs.update { $0.append(s) } }
      self.readLoop(c)
    }
  }
}

final class LockBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  func get() -> T { lock.withLock { value } }
  func update<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

extension LockBox where T == Bool {
  fileprivate func claim() -> Bool {
    update {
      if $0 { return false }
      $0 = true
      return true
    }
  }
}
