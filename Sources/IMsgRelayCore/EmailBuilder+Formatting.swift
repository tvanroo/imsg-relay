import Foundation
import IMsgCore

extension EmailBuilder {
  // MARK: - Formatting Helpers

  static func makeBaseSubject(
    chat: ChatInfo,
    participants: [ResolvedContactCard],
    isGroup: Bool,
    myName: String?
  ) -> String {
    let trimmedName = chat.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if isGroup {
      if !trimmedName.isEmpty && trimmedName != chat.identifier {
        return "iMessage: \(trimmedName)"
      }
      let names = participants.prefix(4).map(\.displayLabel)
      let suffix = participants.count > 4 ? " +\(participants.count - 4)" : ""
      return "iMessage: \(names.joined(separator: ", "))\(suffix)"
    }
    if let peer = participants.first {
      return "iMessage: \(peer.displayLabel)"
    }
    if participants.isEmpty {
      return "iMessage: Note to Self (\(myName ?? "Me"))"
    }
    return "iMessage: \(trimmedName.isEmpty ? chat.identifier : trimmedName)"
  }

  static func formatSingleMessageText(_ msg: Message, includeQuotes: Bool) -> String {
    var parts: [String] = []
    // Replies and tapbacks can quote a message from a disabled source.
    if includeQuotes, let replyText = msg.replyToText, !replyText.isEmpty {
      let replySender = msg.replyToSender ?? "previous message"
      parts.append("> Replying to \(replySender): \"\(replyText)\"")
    }
    if msg.isReaction {
      let emoji = msg.reactionType?.emoji ?? "👍"
      let name = msg.reactionType?.name ?? "tapback"
      let trimmed = includeQuotes ? msg.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      if msg.isReactionAdd == false {
        parts.append("[Removed \(emoji) \(name)] \(trimmed)")
      } else if !trimmed.isEmpty {
        parts.append("\(emoji) [Tapback: \(name)] \(trimmed)")
      } else {
        parts.append("\(emoji) [Tapback: \(name)]")
      }
    } else if let mutation = msg.mutationEvent {
      switch mutation {
      case .edited:
        parts.append("[Edited] \(msg.text)")
      case .unsent:
        parts.append("[Message unsent]")
      }
    } else if !msg.text.isEmpty {
      parts.append(msg.text)
    } else if msg.attachmentsCount > 0 {
      parts.append(
        "[Sent \(msg.attachmentsCount) attachment\(msg.attachmentsCount == 1 ? "" : "s")]")
    }
    return parts.joined(separator: "\n")
  }

  static func formatParticipantsMetadata(
    meLabel: String,
    participants: [ResolvedContactCard]
  ) -> String {
    var list: [String] = [meLabel]
    for p in participants {
      var details: [String] = []
      if !p.normalizedHandle.isEmpty { details.append(p.normalizedHandle) }
      if let email = p.primaryEmail, email != p.normalizedHandle { details.append(email) }
      if let name = p.fullName, !name.isEmpty {
        list.append("\(name) (\(details.joined(separator: ", ")))")
      } else {
        list.append(p.rawHandle)
      }
    }
    return list.joined(separator: "; ")
  }

  static func formatRolloverPlain(
    previous: ThreadStateRecord,
    participantsSummary: String,
    recap: [CachedRecapMessage]
  ) -> String {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyy-MM-dd HH:mm"

    var lines: [String] = [
      "--- Continuation from previous thread (Part \(previous.partNumber), "
        + "Gmail Thread ID: \(previous.currentGmailThreadID), \(previous.messageCount) messages, "
        + "\(df.string(from: previous.firstMessageAt)) to \(df.string(from: previous.updatedAt))) ---",
      "Participants: \(participantsSummary)",
    ]
    if !recap.isEmpty {
      lines.append("")
      lines.append("Recent context before rollover:")
      for item in recap {
        lines.append("> [\(df.string(from: item.sentAt))] \(item.senderLabel): \(item.bodyPreview)")
      }
    }
    lines.append("---")
    return lines.joined(separator: "\n")
  }

  static func formatRolloverHTML(
    previous: ThreadStateRecord,
    participantsSummary: String,
    recap: [CachedRecapMessage]
  ) -> String {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyy-MM-dd HH:mm"

    let recapHTML = recap.map { item in
      "<div style=\"margin:2px 0;\"><strong>\(Self.escapeHTML(item.senderLabel))</strong> "
        + "<span style=\"color:#888;\">[\(df.string(from: item.sentAt))]</span>: \(Self.escapeHTML(item.bodyPreview))</div>"
    }.joined()

    return """
      <blockquote style="border-left:3px solid #d2d2d7;margin:0 0 14px 0;padding:8px 12px;background:#f5f5f7;color:#424245;font-size:12px;">
        <div><strong>Continuation from Part \(previous.partNumber)</strong> (Gmail Thread ID: \
      <code>\(Self.escapeHTML(previous.currentGmailThreadID))</code>, \(previous.messageCount) messages)</div>
        <div>Participants: \(Self.escapeHTML(participantsSummary))</div>
        \(recap.isEmpty ? "" : "<div style=\"margin-top:6px;\"><em>Recent context before rollover:</em>\(recapHTML)</div>")
      </blockquote>
      """
  }
}

extension EmailBuilder {
  // MARK: - MIME Assembly

  // A line break in untrusted metadata must not end the headers before the notice.
  private static func headerLine(_ value: String) -> String {
    value.components(separatedBy: .newlines).joined(separator: " ")
  }

  static func assembleMIME(
    headers: [(String, String)],
    plainBody: String,
    htmlBody: String,
    attachments: [PreparedAttachment]
  ) -> Data {
    let altBoundary = "imsg-alt-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    var out = ""
    for (k, v) in headers {
      out += "\(k): \(headerLine(v))\r\n"
    }

    if attachments.isEmpty {
      out += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
      out += Self.alternativeParts(boundary: altBoundary, plainBody: plainBody, htmlBody: htmlBody)
      return Data(out.utf8)
    }

    let mixedBoundary = "imsg-mix-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    out += "Content-Type: multipart/mixed; boundary=\"\(mixedBoundary)\"\r\n\r\n"

    // Alternative text/html part
    out += "--\(mixedBoundary)\r\n"
    out += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
    out += Self.alternativeParts(boundary: altBoundary, plainBody: plainBody, htmlBody: htmlBody)
    out += "\r\n"

    // Attachment parts
    for att in attachments {
      let safeName = headerLine(att.filename).replacingOccurrences(of: "\"", with: "_")
      out += "--\(mixedBoundary)\r\n"
      out += "Content-Type: \(headerLine(att.mimeType)); name=\"\(safeName)\"\r\n"
      out += "Content-Disposition: attachment; filename=\"\(safeName)\"\r\n"
      out += "Content-Transfer-Encoding: base64\r\n\r\n"
      out += att.data.base64EncodedString(options: [
        .lineLength76Characters, .endLineWithCarriageReturn,
      ])
      out += "\r\n"
    }

    out += "--\(mixedBoundary)--\r\n"
    return Data(out.utf8)
  }

  private static func alternativeParts(boundary: String, plainBody: String, htmlBody: String)
    -> String
  {
    let plainB64 = Data(plainBody.utf8).base64EncodedString(options: [
      .lineLength76Characters, .endLineWithCarriageReturn,
    ])
    let htmlB64 = Data(htmlBody.utf8).base64EncodedString(options: [
      .lineLength76Characters, .endLineWithCarriageReturn,
    ])
    return """
      --\(boundary)\r
      Content-Type: text/plain; charset="UTF-8"\r
      Content-Transfer-Encoding: base64\r
      \r
      \(plainB64)\r
      --\(boundary)\r
      Content-Type: text/html; charset="UTF-8"\r
      Content-Transfer-Encoding: base64\r
      \r
      \(htmlB64)\r
      --\(boundary)--\r\n
      """
  }

  public static func formatAddress(name: String?, email: String) -> String {
    guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return email
    }
    let clean = name.replacingOccurrences(of: "\"", with: "'")
    if clean.allSatisfy({ $0.isASCII && $0 != "\r" && $0 != "\n" }) {
      return "\"\(clean)\" <\(email)>"
    }
    return "\(encodeHeaderValue(clean)) <\(email)>"
  }

  public static func encodeHeaderValue(_ value: String) -> String {
    let singleLine =
      value
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
    if singleLine.allSatisfy(\.isASCII) {
      return singleLine
    }
    let b64 = Data(singleLine.utf8).base64EncodedString()
    return "=?UTF-8?B?\(b64)?="
  }

  public static func rfc2822Date(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    return formatter.string(from: date)
  }

  private static func safeLocalPart(_ raw: String) -> String {
    let filtered = raw.filter {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_")
    }
    return filtered.isEmpty ? "chat" : filtered
  }

  static func escapeHTML(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }
}
