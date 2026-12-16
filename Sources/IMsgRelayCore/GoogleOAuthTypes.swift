import Foundation

public struct GoogleOAuthTokens: Codable, Sendable, Equatable {
  public let accessToken: String
  public let refreshToken: String
  public let expiresAt: Date
  public let scope: String
  public let tokenType: String

  public init(
    accessToken: String,
    refreshToken: String,
    expiresAt: Date,
    scope: String,
    tokenType: String = "Bearer"
  ) {
    self.accessToken = accessToken
    self.refreshToken = refreshToken
    self.expiresAt = expiresAt
    self.scope = scope
    self.tokenType = tokenType
  }

  public var isExpired: Bool {
    Date().addingTimeInterval(60) >= expiresAt
  }
}

public enum GoogleOAuthError: Error, LocalizedError, Sendable {
  case missingClientID
  case notAuthenticated
  case invalidCallback(String)
  case tokenExchangeFailed(Int, String)
  case listenerFailed(String)
  case cancelled
  case destinationMismatch
  case clientMismatch
  case missingScopes
  case noSources

  public var errorDescription: String? {
    switch self {
    case .missingClientID:
      return "Google OAuth Client ID is not configured."
    case .notAuthenticated:
      return "Not signed in to Google. Open Messages → Gmail and reconnect the account."
    case .invalidCallback:
      return "Google sign-in could not be verified. Please sign in again."
    case .tokenExchangeFailed(let code, _):
      return
        "Google token exchange failed (HTTP \(code)). Check your OAuth client and sign in again."
    case .listenerFailed:
      return "Could not start the local Google sign-in listener."
    case .cancelled:
      return "Google sign-in cancelled."
    case .destinationMismatch:
      return "Choose the Google account whose primary email matches this destination."
    case .clientMismatch:
      return "The OAuth client changed. Check the client ID and sign in to this destination again."
    case .missingScopes:
      return "Sign in again and grant the permissions needed by the selected sources."
    case .noSources:
      return "Select a source before connecting this Google account."
    }
  }
}

extension Data {
  public func base64URLEncodedString() -> String {
    self.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
