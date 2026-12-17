import Foundation
import RelayCore

extension EmailBuilder {
  /// Local mailbox insertion only. Never construct recipient headers or expose a source ID.
  public static func voicemail(
    reference: String, date: Date, duration: Double, maskedCaller: String?,
    whisper: String?, apple: String?, audio: Data?, fileExtension: String?
  ) throws -> Data {
    guard reference.count == 64, reference.allSatisfy(\.isHexDigit),
      duration.isFinite, duration > 0, duration <= 600,
      whisper != nil || apple != nil
    else { throw GmailClientError.invalidResponse }
    let stamp = rfc2822Date(date)
    let headers = [
      ("From", "Mac Relay <voicemail@mac-relay.invalid>"),
      ("Subject", "Voicemail \(stamp)"),
      ("Date", stamp),
      ("Message-ID", "<\(reference)@voicemail.mac-relay.invalid>"),
      ("MIME-Version", "1.0"),
    ]
    let caller = maskedCaller?.filter(\.isNumber).suffix(4) ?? ""
    var body = "\(stamp) · \(Int(duration.rounded())) seconds"
    if caller.count == 4 { body += " · •••\(caller)" }
    body += "\n\nWhisper transcript\n\(whisper ?? "Unavailable")"
    body += "\n\nApple transcript\n\(apple ?? "Unavailable")"
    var attachments = [PreparedAttachment]()
    if let audio {
      let types = ["amr": "audio/amr", "m4a": "audio/mp4", "mov": "audio/quicktime"]
      guard !audio.isEmpty, audio.count <= 10_000_000, let ext = fileExtension,
        let type = types[ext]
      else { throw GmailClientError.invalidResponse }
      attachments.append(
        PreparedAttachment(filename: "voicemail.\(ext)", mimeType: type, data: audio))
    }
    if let notice = SourceNotice.text(for: "voicemail") {
      body = notice + "\n\n" + body
    }
    return assembleMIME(
      headers: headers, plainBody: body, htmlBody: "<pre>\(escapeHTML(body))</pre>",
      attachments: attachments)
  }
}
