import Foundation
import Testing

@testable import RelayMCP

func pairingAccessResponse(_ req: URLRequest) throws -> CloudHTTPResponse {
  let ok: (Int, String) -> CloudHTTPResponse = { .init(statusCode: $0, body: Data($1.utf8)) }
  let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
  if let access = body?["access"] as? [String: Any] {
    #expect(
      Set(access.keys) == [
        "sources", "contentSources", "preview", "assistantSend", "assistantReceive",
      ])
    #expect(access["sources"] as? [String] == ["mail", "photos"])
    #expect(access["contentSources"] as? [String] == ["mail"])
    #expect(access["assistantReceive"] as? Bool == true)
    #expect(access["assistantSend"] as? Bool == false)
    #expect(access["preview"] as? Bool == false)
    return ok(200, #"{"approved":true,"grantId":"33333333-3333-4444-8555-666666666666"}"#)
  }
  return ok(200, #"{"approved":true}"#)
}

func checkModernPairing(_ client: LiveCloudBridgeClient, testDevId: String) async throws {
  let confirmed = try await client.approvePairing(
    deviceId: testDevId, requestId: "22222222-3333-4444-8555-666666666666",
    access: CloudPairingAccess(
      sources: [.photos, .mail], contentSources: [.mail], preview: false,
      assistantSend: false, assistantReceive: true))
  #expect(confirmed == "33333333-3333-4444-8555-666666666666")
}
