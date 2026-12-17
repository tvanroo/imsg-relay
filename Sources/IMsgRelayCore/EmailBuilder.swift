import Foundation
import IMsgCore
import RelayCore

#if os(macOS)
  import ImageIO
  import UniformTypeIdentifiers
#endif

public struct PreparedAttachment: Sendable, Equatable {
  public let filename: String
  public let mimeType: String
  public let data: Data

  public init(filename: String, mimeType: String, data: Data) {
    self.filename = filename
    self.mimeType = mimeType
    self.data = data
  }
}

public struct BuiltEmail: Sendable, Equatable {
  public let rfcMessageID: String
  public let subject: String
  public let subjectBase: String
  public let rawMimeData: Data
  public let gmailThreadID: String?
  public let isRollover: Bool
  public let partNumber: Int
  public let labelNames: [String]
  public let recapEntries: [CachedRecapMessage]
  public let includedAttachmentCount: Int
  public let omittedAttachmentNotes: [String]
}

public struct EmailBuilder: Sendable {
  private let normalizer: RelayPhoneNormalizer

  public init(normalizer: RelayPhoneNormalizer = RelayPhoneNormalizer()) {
    self.normalizer = normalizer
  }

  public func build(
    messages: [Message],
    chat: ChatInfo,
    participants: [ResolvedContactCard],
    senderCard: ResolvedContactCard?,
    myCard: ResolvedContactCard? = nil,
    attachmentsByMessageID: [Int64: [AttachmentMeta]],
    existingThread: ThreadStateRecord?,
    rolloverRecap: [CachedRecapMessage],
    config: RelayConfig
  ) -> BuiltEmail {
    precondition(!messages.isEmpty, "EmailBuilder.build requires at least one message")

    let firstMsg = messages.first!
    let lastMsg = messages.last!
    let userEmail = config.userEmail.isEmpty ? "me@imessage.local" : config.userEmail

    // Build set of all handles belonging to the local user ("Me") so we never emit
    // `<own-number>@imessage.local` as an external sender or Cc participant.
    var ownHandles = Set<String>()
    if !config.userEmail.isEmpty {
      ownHandles.insert(
        config.userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
    for h in config.myHandles {
      let norm = normalizer.normalizeHandle(h, defaultRegion: config.defaultRegion)
      if !norm.isEmpty { ownHandles.insert(norm) }
    }
    if let lastAddressed = chat.lastAddressedHandle, !lastAddressed.isEmpty {
      let norm = normalizer.normalizeHandle(lastAddressed, defaultRegion: config.defaultRegion)
      if !norm.isEmpty { ownHandles.insert(norm) }
    }
    if let myCard {
      for p in myCard.phones where !p.isEmpty { ownHandles.insert(p) }
      for e in myCard.emails where !e.isEmpty { ownHandles.insert(e.lowercased()) }
    }

    let myName: String? = {
      let explicit = config.myDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
      if !explicit.isEmpty { return explicit }
      if let cardName = myCard?.fullName, !cardName.isEmpty { return cardName }
      return nil
    }()

    let normalizedFirstSender = normalizer.normalizeHandle(
      firstMsg.sender, defaultRegion: config.defaultRegion)
    let effectiveIsFromMe =
      firstMsg.isFromMe
      || (!normalizedFirstSender.isEmpty && ownHandles.contains(normalizedFirstSender))

    let externalParticipants = participants.filter { !ownHandles.contains($0.normalizedHandle) }
    let isGroup = externalParticipants.count > 1 || chat.identifier.hasPrefix("chat")

    // Determine thread state & rollover
    let shouldRollover: Bool
    let partNumber: Int
    let gmailThreadID: String?
    let subjectBase: String

    if let existing = existingThread {
      subjectBase =
        existing.subjectBase.isEmpty
        ? Self.makeBaseSubject(
          chat: chat, participants: externalParticipants, isGroup: isGroup, myName: myName)
        : existing.subjectBase
      if existing.messageCount >= config.threadRolloverLimit {
        shouldRollover = true
        partNumber = existing.partNumber + 1
        gmailThreadID = nil
      } else {
        shouldRollover = false
        partNumber = existing.partNumber
        gmailThreadID = existing.currentGmailThreadID
      }
    } else {
      subjectBase = Self.makeBaseSubject(
        chat: chat, participants: externalParticipants, isGroup: isGroup, myName: myName)
      shouldRollover = false
      partNumber = 1
      gmailThreadID = nil
    }

    let subject = partNumber > 1 ? "\(subjectBase) (Part \(partNumber))" : subjectBase
    let primaryGUID =
      lastMsg.guid.isEmpty
      ? "row-\(lastMsg.rowID)-\(Int(lastMsg.date.timeIntervalSince1970))" : lastMsg.guid
    let safeGUID = primaryGUID.filter {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_")
    }
    let rfcMessageID = "<imsg.\(safeGUID)@imessage.local>"

    // Addressing: keep as close to a natural Gmail email exchange as possible
    let fromHeader: String
    let toHeader: String
    let ccHeader: String?

    let meAddress = Self.formatAddress(name: myName, email: userEmail)

    if effectiveIsFromMe {
      fromHeader = meAddress
      if externalParticipants.isEmpty {
        // Self-message (Note to Self)
        toHeader = meAddress
        ccHeader = nil
      } else if externalParticipants.count == 1 {
        let p = externalParticipants[0]
        toHeader = Self.formatAddress(name: p.rfcDisplayName, email: p.rfcEmailAddress)
        ccHeader = nil
      } else {
        let firstPeer = externalParticipants[0]
        toHeader = Self.formatAddress(
          name: firstPeer.rfcDisplayName, email: firstPeer.rfcEmailAddress)
        ccHeader = externalParticipants.dropFirst()
          .map { Self.formatAddress(name: $0.rfcDisplayName, email: $0.rfcEmailAddress) }
          .joined(separator: ", ")
      }
    } else {
      let resolvedSender =
        senderCard
        ?? ResolvedContactCard(
          fullName: nil,
          rawHandle: firstMsg.sender,
          normalizedHandle: firstMsg.sender
        )
      fromHeader = Self.formatAddress(
        name: resolvedSender.rfcDisplayName, email: resolvedSender.rfcEmailAddress)
      toHeader = meAddress
      if isGroup {
        let others = externalParticipants.filter {
          $0.normalizedHandle != resolvedSender.normalizedHandle
        }
        ccHeader =
          others.isEmpty
          ? nil
          : others.map { Self.formatAddress(name: $0.rfcDisplayName, email: $0.rfcEmailAddress) }
            .joined(separator: ", ")
      } else {
        ccHeader = nil
      }
    }

    // Attachments filtering + HEIC->JPEG conversion
    var preparedAttachments: [PreparedAttachment] = []
    var omittedNotes: [String] = []
    for msg in messages {
      let metas = attachmentsByMessageID[msg.rowID] ?? []
      for meta in metas {
        switch Self.processAttachment(meta, config: config) {
        case .include(let prepared):
          preparedAttachments.append(prepared)
        case .omit(let note):
          omittedNotes.append(config.hasScopedServices ? "[Attachment omitted]" : note)
        }
      }
    }

    // Build Plain Text & HTML bodies
    let myPhoneList = ownHandles.filter { !$0.contains("@") }.sorted()
    let myIdentitySuffix = myPhoneList.isEmpty ? "" : " (\(myPhoneList.joined(separator: ", ")))"
    let meLabel =
      myName.map { "Me: \($0) <\(userEmail)>\(myIdentitySuffix)" }
      ?? "Me <\(userEmail)>\(myIdentitySuffix)"
    let senderLabel = effectiveIsFromMe ? meLabel : (senderCard?.displayLabel ?? firstMsg.sender)
    let participantsSummary = Self.formatParticipantsMetadata(
      meLabel: meLabel,
      participants: externalParticipants
    )

    var plainSections: [String] = []
    var htmlSections: [String] = []

    if let notice = SourceNotice.text(for: "messages") {
      plainSections.append(notice)
      htmlSections.append("<p>\(Self.escapeHTML(notice))</p>")
    }

    if shouldRollover, let prev = existingThread {
      // Legacy cache entries have no transport or filter provenance.
      let safeRecap = config.hasScopedServices ? [] : rolloverRecap
      let rolloverText = Self.formatRolloverPlain(
        previous: prev,
        participantsSummary: participantsSummary,
        recap: safeRecap
      )
      plainSections.append(rolloverText)
      htmlSections.append(
        Self.formatRolloverHTML(
          previous: prev,
          participantsSummary: participantsSummary,
          recap: safeRecap
        ))
    }

    var recapEntries: [CachedRecapMessage] = []
    let timeFormatter = DateFormatter()
    timeFormatter.locale = Locale(identifier: "en_US_POSIX")
    timeFormatter.dateFormat = "HH:mm"

    for msg in messages {
      let bodyText = Self.formatSingleMessageText(msg, includeQuotes: !config.hasScopedServices)
      let preview = String(bodyText.prefix(240))
      recapEntries.append(
        CachedRecapMessage(
          sentAt: msg.date,
          senderLabel: effectiveIsFromMe
            ? (myName ?? "Me") : (senderCard?.displayLabel ?? msg.sender),
          bodyPreview: preview
        ))

      if messages.count > 1 {
        let ts = timeFormatter.string(from: msg.date)
        plainSections.append("[\(ts)] \(bodyText)")
        htmlSections.append(
          "<p style=\"margin:0 0 8px 0;\"><span style=\"color:#666;font-size:12px;\">[\(ts)]</span> "
            + "\(Self.escapeHTML(bodyText).replacingOccurrences(of: "\n", with: "<br>"))</p>"
        )
      } else {
        plainSections.append(bodyText)
        htmlSections.append(
          "<p style=\"margin:0 0 8px 0;\">\(Self.escapeHTML(bodyText).replacingOccurrences(of: "\n", with: "<br>"))</p>"
        )
      }
    }

    if !omittedNotes.isEmpty {
      let notesBlock = omittedNotes.joined(separator: "\n")
      plainSections.append(notesBlock)
      let htmlNotes = omittedNotes.map {
        "<div style=\"color:#666;font-style:italic;font-size:13px;\">\(Self.escapeHTML($0))</div>"
      }.joined()
      htmlSections.append(htmlNotes)
    }

    // Compact AI-agent context footer
    let serviceLabel =
      config.hasScopedServices || chat.service.isEmpty ? firstMsg.service : chat.service
    let footerPlain = """
      --
      Channel: \(serviceLabel.isEmpty ? "iMessage" : serviceLabel)\(isGroup ? " (Group)" : "")
      Sender: \(senderLabel)\(effectiveIsFromMe ? "" : " | Handle: \(firstMsg.sender)")
      Participants: \(participantsSummary)
      Chat ID: \(chat.identifier)
      """
    plainSections.append(footerPlain)

    let footerHTML = """
      <hr style="border:none;border-top:1px solid #e5e5e5;margin:16px 0 8px 0;">
      <div style="color:#6e6e73;font-size:12px;line-height:1.5;">
        <strong>Channel:</strong> \(Self.escapeHTML(serviceLabel.isEmpty ? "iMessage" : serviceLabel))\(isGroup ? " (Group)" : "")<br>
        <strong>Sender:</strong> \(Self.escapeHTML(senderLabel))\(effectiveIsFromMe ? "" : " (\(Self.escapeHTML(firstMsg.sender)))")<br>
        <strong>Participants:</strong> \(Self.escapeHTML(participantsSummary))<br>
        <strong>Chat ID:</strong> <code>\(Self.escapeHTML(chat.identifier))</code>
      </div>
      """
    htmlSections.append(footerHTML)

    let plainBody = plainSections.joined(separator: "\n\n")
    let htmlBody = """
      <!doctype html>
      <html><body style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;\
      font-size:14px;color:#1d1d1f;line-height:1.45;">
      \(htmlSections.joined(separator: "\n"))
      </body></html>
      """

    // Labels
    var labels: [String] = [config.rootLabel]
    if config.addServiceSublabels {
      if isGroup {
        labels.append("\(config.rootLabel)/Group")
      }
      if serviceLabel.lowercased() == "sms" {
        labels.append("\(config.rootLabel)/SMS")
      }
    }

    // Assemble RFC 2822 MIME message
    var headers: [(String, String)] = [
      ("From", fromHeader),
      ("To", toHeader),
    ]
    if let ccHeader, !ccHeader.isEmpty {
      headers.append(("Cc", ccHeader))
    }
    headers.append(contentsOf: [
      ("Subject", Self.encodeHeaderValue(subject)),
      ("Date", Self.rfc2822Date(lastMsg.date)),
      ("Message-ID", rfcMessageID),
      ("MIME-Version", "1.0"),
      ("X-IMsg-Chat-ID", chat.identifier),
      ("X-IMsg-Service", serviceLabel.isEmpty ? "iMessage" : serviceLabel),
      ("X-IMsg-GUID", primaryGUID),
      ("X-IMsg-Part", String(partNumber)),
      ("X-IMsg-Participants", Self.encodeHeaderValue(participantsSummary)),
    ])
    if !shouldRollover, let prev = existingThread, !prev.lastRFCMessageID.isEmpty {
      headers.append(("In-Reply-To", prev.lastRFCMessageID))
      headers.append(("References", prev.lastRFCMessageID))
    }

    let mimeData = Self.assembleMIME(
      headers: headers,
      plainBody: plainBody,
      htmlBody: htmlBody,
      attachments: preparedAttachments
    )

    return BuiltEmail(
      rfcMessageID: rfcMessageID,
      subject: subject,
      subjectBase: subjectBase,
      rawMimeData: mimeData,
      gmailThreadID: gmailThreadID,
      isRollover: shouldRollover,
      partNumber: partNumber,
      labelNames: labels,
      recapEntries: recapEntries,
      includedAttachmentCount: preparedAttachments.count,
      omittedAttachmentNotes: omittedNotes
    )
  }
}

extension EmailBuilder {
  // MARK: - Attachment Processing & HEIC Conversion

  private enum AttachmentOutcome {
    case include(PreparedAttachment)
    case omit(String)
  }

  private static func processAttachment(_ meta: AttachmentMeta, config: RelayConfig)
    -> AttachmentOutcome
  {
    let displayName =
      meta.transferName.isEmpty
      ? URL(fileURLWithPath: meta.originalPath).lastPathComponent
      : meta.transferName
    let isImage = Self.isImageAttachment(meta)

    if isImage && !config.relayImages {
      return .omit("[Image omitted by settings: \(displayName)]")
    }
    if !isImage && !config.relayOtherAttachments {
      return .omit("[Attachment omitted by settings: \(displayName)]")
    }
    if meta.missing {
      return .omit("[Attachment unavailable on disk: \(displayName)]")
    }

    let sourcePath = meta.convertedPath ?? meta.originalPath
    guard FileManager.default.fileExists(atPath: sourcePath),
      let rawData = try? Data(contentsOf: URL(fileURLWithPath: sourcePath))
    else {
      return .omit("[Attachment unreadable: \(displayName)]")
    }

    var finalData = rawData
    var finalName = displayName
    var finalMime =
      meta.convertedMimeType ?? (meta.mimeType.isEmpty ? "application/octet-stream" : meta.mimeType)

    if isImage && config.convertHeicToJpeg && Self.isHEIC(meta: meta, path: sourcePath) {
      if let jpeg = Self.convertImageToJPEG(data: rawData) {
        finalData = jpeg
        finalMime = "image/jpeg"
        let base = URL(fileURLWithPath: displayName).deletingPathExtension().lastPathComponent
        finalName = "\(base).jpg"
      }
    }

    if Int64(finalData.count) > config.maxAttachmentBytes {
      let mb = String(format: "%.1f", Double(finalData.count) / (1024.0 * 1024.0))
      return .omit(
        "[Attachment exceeds \(config.maxAttachmentSizeMB) MB limit: \(finalName) (\(mb) MB)]")
    }

    return .include(PreparedAttachment(filename: finalName, mimeType: finalMime, data: finalData))
  }

  public static func isImageAttachment(_ meta: AttachmentMeta) -> Bool {
    if meta.mimeType.lowercased().hasPrefix("image/") { return true }
    let uti = meta.uti.lowercased()
    if uti.contains("image") || uti.contains("heic") || uti.contains("heif")
      || uti.contains("jpeg") || uti.contains("png") || uti.contains("gif") || uti.contains("webp")
    {
      return true
    }
    let ext = URL(fileURLWithPath: meta.originalPath).pathExtension.lowercased()
    return ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tiff"].contains(ext)
  }

  private static func isHEIC(meta: AttachmentMeta, path: String) -> Bool {
    let mime = meta.mimeType.lowercased()
    let uti = meta.uti.lowercased()
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    return mime == "image/heic" || mime == "image/heif"
      || uti.contains("heic") || uti.contains("heif")
      || ext == "heic" || ext == "heif"
  }

  public static func convertImageToJPEG(data: Data, quality: CGFloat = 0.85) -> Data? {
    #if os(macOS)
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
      else {
        return nil
      }
      let outData = NSMutableData()
      guard
        let destination = CGImageDestinationCreateWithData(
          outData, UTType.jpeg.identifier as CFString, 1, nil)
      else {
        return nil
      }
      let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
      CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        return nil
      }
      return outData as Data
    #else
      return nil
    #endif
  }
}
