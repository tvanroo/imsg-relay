import Foundation

/// Mac Relay's own XMP namespace keeps warnings separate from EXIF and user descriptions.
package enum PhotoSourceXMP {
  package static var attribute: String? {
    guard let notice = SourceNotice.text(for: "photos") else { return nil }
    let escaped =
      notice
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
    return "macrelay:SourceNotice=\"\(escaped)\""
  }

  static var noticeOnly: Data? {
    guard let attribute else { return nil }
    let xml = """
      <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:macrelay="https://vanroojen.com/ns/mac-relay/1.0/" \(attribute)/>
        </rdf:RDF>
      </x:xmpmeta>
      """
    return Data(xml.utf8)
  }
}
