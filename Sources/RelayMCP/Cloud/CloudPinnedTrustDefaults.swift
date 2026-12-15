import CryptoKit
import Foundation

public enum CloudPinnedTrustEnvironment: String, Sendable {
  case staging
  case production
}

/// Pinned public Ed25519 verifying keys for Mac Relay Staging and Production planes.
/// Public verifying keys only; private signing keys live exclusively in BSM (`MacRelay`).
public enum CloudPinnedTrustDefaults {
  public static let stagingEntitlementKID = "ent-v1"
  public static let stagingEntitlementPublicKeyB64URL =
    "9su21g83YIhCbtRuvM2Qq_kkzI_d7LjPsToC5fbn058"
  public static let stagingGatewayPublicKeyB64URL =
    "dpyQ3dQoTBuR21zZw3JoBCl-VY8Tc_aCfIBm9SVnx68"

  public static let productionEntitlementKID = "ent-v1"
  public static let productionEntitlementPublicKeyB64URL =
    "67c-gbKRWoiP3nVj9_B67zZtHPh3dB6WdmpN8UcjPS4"
  public static let productionGatewayPublicKeyB64URL =
    "teYaMw5iK4AlSPrrytE2QVt-lFUyMSiJ8NKbO9BtBNo"

  public static func entitlementPublicKeys(
    for environment: CloudPinnedTrustEnvironment
  ) -> [String: Curve25519.Signing.PublicKey] {
    switch environment {
    case .staging:
      return [
        stagingEntitlementKID: decodePublicKey(stagingEntitlementPublicKeyB64URL)
      ]
    case .production:
      return [
        productionEntitlementKID: decodePublicKey(productionEntitlementPublicKeyB64URL)
      ]
    }
  }

  public static func gatewayPublicKey(
    for environment: CloudPinnedTrustEnvironment
  ) -> Curve25519.Signing.PublicKey {
    switch environment {
    case .staging:
      return decodePublicKey(stagingGatewayPublicKeyB64URL)
    case .production:
      return decodePublicKey(productionGatewayPublicKeyB64URL)
    }
  }

  private static func decodePublicKey(_ rawB64URL: String) -> Curve25519.Signing.PublicKey {
    guard let data = Base64URLCodec.decode(rawB64URL),
      data.count == 32,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data)
    else {
      preconditionFailure("Invalid compile-time pinned Ed25519 public key.")
    }
    return key
  }
}
