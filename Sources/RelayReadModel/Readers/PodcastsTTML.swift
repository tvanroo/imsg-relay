import Foundation

#if canImport(FoundationXML)
  import FoundationXML
#endif

/// Accept the text portion of TTML cues only. No styling, links or external resources.
final class PodcastsTTML: NSObject, XMLParserDelegate {
  static let maxBytes = 2 * 1024 * 1024
  private static let namespace = "http://www.w3.org/ns/ttml"
  private let deadline: ContinuousClock.Instant
  private var stack: [String] = []
  private var cues = 0
  private var observedBody = false
  private var inCue = false
  private var content = ""
  private var invalid = false

  private init(deadline: ContinuousClock.Instant) {
    self.deadline = deadline
  }

  static func text(_ data: Data, deadline: ContinuousClock.Instant) -> TruncationResult? {
    // Accept UTF-8 only, so a declaration cannot be hidden in a different byte encoding.
    guard !data.isEmpty, data.count <= maxBytes, !data.contains(0),
      let xml = String(data: data, encoding: .utf8),
      !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
      !xml.contains("<?xml-stylesheet"),
      ContinuousClock.now < deadline, !Task.isCancelled
    else { return nil }
    if let declaration = xml.range(of: "<?xml") {
      guard let end = xml[declaration.upperBound...].range(of: "?>") else { return nil }
      let header = xml[declaration.upperBound..<end.lowerBound].lowercased()
      if header.contains("encoding") {
        let compact = header.filter { !$0.isWhitespace }
        guard compact.contains("encoding=\"utf-8\"") || compact.contains("encoding='utf-8'") else {
          return nil
        }
      }
    }
    let delegate = PodcastsTTML(deadline: deadline)
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    guard parser.parse(), parser.parserError == nil, !delegate.invalid,
      delegate.stack.isEmpty, delegate.cues > 0, ContinuousClock.now < deadline, !Task.isCancelled
    else { return nil }
    let cleaned = ReaderPrivacy.clean(delegate.content)
    return cleaned.isEmpty
      ? nil : truncateUTF8OrChars(cleaned, maxCharacters: 24_576, maxUTF8Bytes: 24_576)
  }

  private func reject(_ parser: XMLParser) {
    invalid = true
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
  ) {
    guard ContinuousClock.now < deadline, !Task.isCancelled, stack.count < 32 else {
      return reject(parser)
    }
    if stack.isEmpty {
      guard elementName == "tt", namespaceURI == Self.namespace else { return reject(parser) }
    } else if stack.contains("head") {
      // Ignore the entire header including metadata written in private namespaces.
    } else if elementName == "head", stack == ["tt"], !observedBody {
      guard namespaceURI == Self.namespace else { return reject(parser) }
    } else {
      guard namespaceURI == Self.namespace else { return reject(parser) }
      switch elementName {
      case "body":
        guard stack == ["tt"], !observedBody else { return reject(parser) }
        observedBody = true
      case "div", "p":
        guard stack.last == "body" || stack.last == "div" else { return reject(parser) }
        if elementName == "p" {
          cues += 1
          guard cues <= 2_000 else { return reject(parser) }
          inCue = true
        }
      case "span", "br":
        guard inCue, stack.last == "p" || stack.last == "span" else { return reject(parser) }
        if elementName == "br" { content.append(" ") }
      default:
        return reject(parser)
      }
    }
    stack.append(elementName)
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    guard stack.popLast() == elementName else { return reject(parser) }
    if elementName == "p" && inCue {
      content.append(" ")
      inCue = false
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard inCue else { return }
    guard ContinuousClock.now < deadline, !Task.isCancelled else { return reject(parser) }
    content.append(string)
  }

  func parser(_ parser: XMLParser, foundCDATA cdataBlock: Data) {
    guard let text = String(data: cdataBlock, encoding: .utf8) else { return reject(parser) }
    self.parser(parser, foundCharacters: text)
  }
}
