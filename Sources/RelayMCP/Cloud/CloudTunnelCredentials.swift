import CryptoKit
import Foundation

public struct CloudTunnelCredentials: Sendable {
  public let wssURL: URL, expiresAt: Date, replyGroup: String, sessionEpoch: Int
  public let connectionNonce: String?, gatewayPublicKey: Curve25519.Signing.PublicKey?
  public init(
    wssURL: URL, expiresAt: Date, replyGroup: String, sessionEpoch: Int,
    connectionNonce: String? = nil, gatewayPublicKey: Curve25519.Signing.PublicKey? = nil
  ) {
    self.wssURL = wssURL
    self.expiresAt = expiresAt
    self.replyGroup = replyGroup
    self.sessionEpoch = sessionEpoch
    self.connectionNonce = connectionNonce
    self.gatewayPublicKey = gatewayPublicKey
  }
}

public protocol CloudTunnelNegotiating: Sendable {
  func negotiateTunnel(
    deviceId: String, ephemeralPublicKey: Curve25519.KeyAgreement.PublicKey, policyVersion: Int
  ) async throws -> CloudTunnelCredentials
}
