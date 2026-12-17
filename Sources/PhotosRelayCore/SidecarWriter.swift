import Foundation
import RelayCore

public struct ParsedXMPMetadata: Sendable, Equatable {
  public var assetIdentifier: String?
  public var title: String?
  public var description: String?
  public var keywords: [String]
  public var albums: [String]
  public var dateCreatedISO: String?
  public var gpsLatitude: Double?
  public var gpsLongitude: Double?
  public var gpsAltitude: Double?
  public var favorite: Bool?
  public var enrichmentStatus: String?
  public var faceNames: [String]

  public init(
    assetIdentifier: String? = nil,
    title: String? = nil,
    description: String? = nil,
    keywords: [String] = [],
    albums: [String] = [],
    dateCreatedISO: String? = nil,
    gpsLatitude: Double? = nil,
    gpsLongitude: Double? = nil,
    gpsAltitude: Double? = nil,
    favorite: Bool? = nil,
    enrichmentStatus: String? = nil,
    faceNames: [String] = []
  ) {
    self.assetIdentifier = assetIdentifier
    self.title = title
    self.description = description
    self.keywords = keywords
    self.albums = albums
    self.dateCreatedISO = dateCreatedISO
    self.gpsLatitude = gpsLatitude
    self.gpsLongitude = gpsLongitude
    self.gpsAltitude = gpsAltitude
    self.favorite = favorite
    self.enrichmentStatus = enrichmentStatus
    self.faceNames = faceNames
  }
}

public enum SidecarWriter {
  private struct CanonicalMetadataPayload: Codable {
    let assetID: String
    let creationDateISO: String
    let mediaType: String
    let mediaSubtypes: [String]
    let isFavorite: Bool
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?
    let albumNames: [String]
    let caption: String?
    let title: String?
    let keywords: [String]
    let faceRegions: [FaceRegion]
  }

  public static func computeRevisionFingerprint(
    asset: PhotosAssetDescriptor,
    componentDigests: [ManifestComponent]
  ) throws -> String {
    let sortedMedia =
      componentDigests
      .filter { $0.role != "metadata_xmp" && $0.role != "manifest" }
      .sorted { $0.filename < $1.filename }
      .map { "\($0.role)|\($0.filename)|\($0.sha256)" }
      .joined(separator: "\n")

    let canonicalMeta = CanonicalMetadataPayload(
      assetID: asset.localIdentifier,
      creationDateISO: formatISO(asset.creationDate),
      mediaType: asset.mediaType,
      mediaSubtypes: asset.mediaSubtypes.sorted(),
      isFavorite: asset.isFavorite,
      latitude: asset.latitude.map { (($0 * 1_000_000).rounded()) / 1_000_000 },
      longitude: asset.longitude.map { (($0 * 1_000_000).rounded()) / 1_000_000 },
      altitude: asset.altitude.map { (($0 * 100).rounded()) / 100 },
      albumNames: asset.albumNames.sorted(),
      caption: asset.caption,
      title: asset.title,
      keywords: asset.keywords.sorted(),
      faceRegions: asset.faceRegions.sorted {
        ($0.personName, $0.centerX, $0.centerY) < ($1.personName, $1.centerX, $1.centerY)
      }
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let metaData = try encoder.encode(canonicalMeta)
    let metaString = String(data: metaData, encoding: .utf8) ?? "{}"

    let combined = "\(sortedMedia)\n---\n\(metaString)"
    return DigestUtils.sha256Hex(string: combined)
  }

  public static func revisionDirectoryName(revisionNumber: Int, fingerprint: String) -> String {
    String(format: "rev-%04d_%@", revisionNumber, String(fingerprint.prefix(8)))
  }

  public static func renderXMP(for asset: PhotosAssetDescriptor) -> String {
    let createdISO = formatISO(asset.creationDate)
    let modifiedISO = formatISO(asset.modificationDate)

    var lines: [String] = []
    lines.append(#"<?xml version="1.0" encoding="UTF-8"?>"#)
    lines.append(#"<x:xmpmeta xmlns:x="adobe:ns:meta/">"#)
    lines.append(#"  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">"#)
    lines.append(#"    <rdf:Description rdf:about="""#)
    lines.append(#"        xmlns:dc="http://purl.org/dc/elements/1.1/""#)
    lines.append(#"        xmlns:xmp="http://ns.adobe.com/xap/1.0/""#)
    lines.append(#"        xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/""#)
    lines.append(#"        xmlns:exif="http://ns.adobe.com/exif/1.0/""#)
    lines.append(#"        xmlns:lr="http://ns.adobe.com/lightroom/1.0/""#)
    lines.append(#"        xmlns:mwg-rs="http://www.metadataworkinggroup.com/schemas/regions/""#)
    lines.append(#"        xmlns:stArea="http://ns.adobe.com/xmp/sType/Area#""#)
    lines.append(#"        xmlns:stDim="http://ns.adobe.com/xmp/sType/Dimensions#""#)
    lines.append(#"        xmlns:macrelay="https://vanroojen.com/ns/mac-relay/1.0/""#)
    lines.append(#"        xmp:CreateDate="\#(xmlEscape(createdISO))""#)
    lines.append(#"        xmp:ModifyDate="\#(xmlEscape(modifiedISO))""#)
    lines.append(#"        photoshop:DateCreated="\#(xmlEscape(createdISO))""#)
    lines.append(#"        exif:DateTimeOriginal="\#(xmlEscape(createdISO))""#)
    lines.append(#"        macrelay:AssetIdentifier="\#(xmlEscape(asset.localIdentifier))""#)
    lines.append(#"        macrelay:Favorite="\#(asset.isFavorite ? "true" : "false")""#)
    lines.append(
      #"        macrelay:EnrichmentStatus="\#(xmlEscape(asset.metadataEnrichmentStatus.label))""#)
    if let attribute = PhotoSourceXMP.attribute {
      lines.append("        " + attribute)
    }
    if let lat = asset.latitude {
      lines.append(#"        exif:GPSLatitude="\#(String(format: "%.6f", lat))""#)
    }
    if let lon = asset.longitude {
      lines.append(#"        exif:GPSLongitude="\#(String(format: "%.6f", lon))""#)
    }
    if let alt = asset.altitude {
      lines.append(#"        exif:GPSAltitude="\#(String(format: "%.2f", alt))""#)
    }
    lines.append(#"        macrelay:MediaType="\#(xmlEscape(asset.mediaType))">"#)

    if let title = asset.title, !title.isEmpty {
      lines.append(#"      <dc:title>"#)
      lines.append(#"        <rdf:Alt>"#)
      lines.append(#"          <rdf:li xml:lang="x-default">\#(xmlEscape(title))</rdf:li>"#)
      lines.append(#"        </rdf:Alt>"#)
      lines.append(#"      </dc:title>"#)
    }

    if let caption = asset.caption, !caption.isEmpty {
      lines.append(#"      <dc:description>"#)
      lines.append(#"        <rdf:Alt>"#)
      lines.append(#"          <rdf:li xml:lang="x-default">\#(xmlEscape(caption))</rdf:li>"#)
      lines.append(#"        </rdf:Alt>"#)
      lines.append(#"      </dc:description>"#)
    }

    let combinedSubjects = Array(Set(asset.keywords + asset.albumNames)).sorted()
    if !combinedSubjects.isEmpty {
      lines.append(#"      <dc:subject>"#)
      lines.append(#"        <rdf:Bag>"#)
      for kw in combinedSubjects {
        lines.append(#"          <rdf:li>\#(xmlEscape(kw))</rdf:li>"#)
      }
      lines.append(#"        </rdf:Bag>"#)
      lines.append(#"      </dc:subject>"#)
    }

    if !asset.albumNames.isEmpty {
      lines.append(#"      <lr:hierarchicalSubject>"#)
      lines.append(#"        <rdf:Bag>"#)
      for album in asset.albumNames.sorted() {
        lines.append(#"          <rdf:li>Album|\#(xmlEscape(album))</rdf:li>"#)
      }
      lines.append(#"        </rdf:Bag>"#)
      lines.append(#"      </lr:hierarchicalSubject>"#)
    }

    if !asset.faceRegions.isEmpty {
      lines.append(#"      <mwg-rs:Regions rdf:parseType="Resource">"#)
      if let pw = asset.pixelWidth, let ph = asset.pixelHeight, pw > 0, ph > 0 {
        lines.append(
          #"        <mwg-rs:AppliedToDimensions stDim:w="\#(pw)" stDim:h="\#(ph)" stDim:unit="pixel"/>"#
        )
      }
      lines.append(#"        <mwg-rs:RegionList>"#)
      lines.append(#"          <rdf:Bag>"#)
      for face in asset.faceRegions {
        lines.append(#"            <rdf:li rdf:parseType="Resource">"#)
        lines.append(#"              <mwg-rs:Name>\#(xmlEscape(face.personName))</mwg-rs:Name>"#)
        lines.append(#"              <mwg-rs:Type>Face</mwg-rs:Type>"#)
        lines.append(
          #"              <mwg-rs:Area stArea:x="\#(String(format: "%.5f", face.centerX))""#
            + #" stArea:y="\#(String(format: "%.5f", face.centerY))""#
            + #" stArea:w="\#(String(format: "%.5f", face.width))""#
            + #" stArea:h="\#(String(format: "%.5f", face.height))" stArea:unit="normalized"/>"#
        )
        lines.append(#"            </rdf:li>"#)
      }
      lines.append(#"          </rdf:Bag>"#)
      lines.append(#"        </mwg-rs:RegionList>"#)
      lines.append(#"      </mwg-rs:Regions>"#)
    }

    lines.append(#"    </rdf:Description>"#)
    lines.append(#"  </rdf:RDF>"#)
    lines.append(#"</x:xmpmeta>"#)
    return lines.joined(separator: "\n") + "\n"
  }

  public static func writeSidecarAndManifest(
    for asset: PhotosAssetDescriptor,
    stagedDirectory: URL,
    exportedMediaComponents: [ManifestComponent],
    revisionNumber: Int,
    fingerprint: String
  ) throws -> ArchiveManifest {
    let revName = revisionDirectoryName(revisionNumber: revisionNumber, fingerprint: fingerprint)
    let xmpText = renderXMP(for: asset)
    let xmpURL = stagedDirectory.appendingPathComponent("metadata.xmp")
    let xmpData = Data(xmpText.utf8)
    try xmpData.write(to: xmpURL, options: .atomic)
    let xmpSha = DigestUtils.sha256Hex(data: xmpData)

    var allComponents = exportedMediaComponents
    allComponents.append(
      ManifestComponent(
        role: "metadata_xmp",
        filename: "metadata.xmp",
        byteSize: Int64(xmpData.count),
        sha256: xmpSha,
        uti: "public.xml",
        originalFilename: "metadata.xmp"
      )
    )

    let manifest = ArchiveManifest(
      assetID: asset.localIdentifier,
      revisionName: revName,
      revisionNumber: revisionNumber,
      revisionFingerprint: fingerprint,
      createdAt: Date(),
      effectiveCreationDate: asset.creationDate,
      mediaType: asset.mediaType,
      mediaSubtypes: asset.mediaSubtypes,
      caption: asset.caption,
      title: asset.title,
      keywords: asset.keywords.sorted(),
      albumNames: asset.albumNames.sorted(),
      latitude: asset.latitude,
      longitude: asset.longitude,
      altitude: asset.altitude,
      pixelWidth: asset.pixelWidth,
      pixelHeight: asset.pixelHeight,
      isFavorite: asset.isFavorite,
      faceRegions: asset.faceRegions,
      metadataEnrichmentStatus: asset.metadataEnrichmentStatus.label,
      components: allComponents
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let manifestData = try encoder.encode(manifest)
    let manifestURL = stagedDirectory.appendingPathComponent("manifest.json")
    try manifestData.write(to: manifestURL, options: .atomic)
    return manifest
  }

  private static func formatISO(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: date)
  }

  private static func xmlEscape(_ raw: String) -> String {
    raw
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }
}

/// Pure Foundation XML reader for verifying XMP sidecars without Apple Photos frameworks.
public final class XMPReader: NSObject, XMLParserDelegate {
  private var parsed = ParsedXMPMetadata()
  private var elementStack: [String] = []
  private var currentText = ""

  public static func parse(fileURL: URL) throws -> ParsedXMPMetadata {
    let data = try Data(contentsOf: fileURL)
    return try parse(data: data)
  }

  public static func parse(data: Data) throws -> ParsedXMPMetadata {
    let reader = XMPReader()
    let parser = XMLParser(data: data)
    parser.delegate = reader
    guard parser.parse() else {
      throw parser.parserError
        ?? NSError(
          domain: "XMPReader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid XMP XML"])
    }
    return reader.parsed
  }

  public func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    elementStack.append(elementName)
    currentText = ""

    if elementName == "rdf:Description" || elementName == "Description" {
      if let v = attributeDict["macrelay:AssetIdentifier"] { parsed.assetIdentifier = v }
      if let v = attributeDict["photoshop:DateCreated"] ?? attributeDict["exif:DateTimeOriginal"] {
        parsed.dateCreatedISO = v
      }
      if let v = attributeDict["exif:GPSLatitude"], let d = Double(v) { parsed.gpsLatitude = d }
      if let v = attributeDict["exif:GPSLongitude"], let d = Double(v) { parsed.gpsLongitude = d }
      if let v = attributeDict["exif:GPSAltitude"], let d = Double(v) { parsed.gpsAltitude = d }
      if let v = attributeDict["macrelay:Favorite"] { parsed.favorite = (v == "true") }
      if let v = attributeDict["macrelay:EnrichmentStatus"] { parsed.enrichmentStatus = v }
    }
  }

  public func parser(_ parser: XMLParser, foundCharacters string: String) {
    currentText += string
  }

  public func parser(
    _ parser: XMLParser,
    didEndElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
    if elementName == "rdf:li", !trimmed.isEmpty {
      if elementStack.contains("dc:title") {
        parsed.title = trimmed
      } else if elementStack.contains("dc:description") {
        parsed.description = trimmed
      } else if elementStack.contains("dc:subject") {
        parsed.keywords.append(trimmed)
      } else if elementStack.contains("lr:hierarchicalSubject") {
        if trimmed.hasPrefix("Album|") {
          parsed.albums.append(String(trimmed.dropFirst("Album|".count)))
        } else {
          parsed.albums.append(trimmed)
        }
      }
    } else if elementName == "mwg-rs:Name" || elementName == "Name" {
      if !trimmed.isEmpty {
        parsed.faceNames.append(trimmed)
      }
    }
    if !elementStack.isEmpty {
      elementStack.removeLast()
    }
    currentText = ""
  }
}
