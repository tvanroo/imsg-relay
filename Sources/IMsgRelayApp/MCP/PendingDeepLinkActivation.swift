import Foundation

struct PendingDeepLinkActivation: Identifiable, Equatable, Sendable {
  let ticket: String
  let url: URL

  var id: String { "\(url.absoluteString)|\(ticket)" }

  var maskedTicketPreview: String {
    guard ticket.count > 8 else { return String(repeating: "•", count: max(4, ticket.count)) }
    let head = ticket.prefix(4)
    let tail = ticket.suffix(4)
    return "\(head)••••\(tail)"
  }
}
