import Foundation

extension IMAPGmailClient {
  /// IMAP4rev1 mailbox names use modified UTF-7 before protocol quoting.
  static func quotedMailbox(_ name: String) -> String {
    var output = ""
    var pending = Data()
    func flush() {
      guard !pending.isEmpty else { return }
      let base64 = pending.base64EncodedString().replacingOccurrences(of: "/", with: ",")
      output += "&" + base64.replacingOccurrences(of: "=", with: "") + "-"
      pending.removeAll(keepingCapacity: true)
    }
    for unit in name.utf16 {
      if (32...126).contains(unit) {
        flush()
        output += unit == 38 ? "&-" : String(UnicodeScalar(UInt8(unit)))
      } else {
        pending.append(UInt8(unit >> 8))
        pending.append(UInt8(truncatingIfNeeded: unit))
      }
    }
    flush()
    return quoteIMAPString(output)
  }
}
