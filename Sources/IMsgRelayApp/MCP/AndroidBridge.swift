#if os(macOS)
  #if !PHONE_STAGING
    import RelayReadModel
  #endif
  import AppKit
  import CryptoKit
  import Foundation
  import Security

  /// Multi-device, staging-only transport. Never uses the production Cloud Bridge identity.
  actor AndroidBridge {
    static let origin = "https://staging-api.mac-relay.com/v1/mobile/"
    let root: URL
    let key: SecKey
    let mac: String
    enum Failure: Error {
      case identity, invalid
      case refused(Int)
      case notPaired, mismatch, save, denied
    }
    static func b64(_ data: Data) -> String {
      data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ value: String) throws -> Data {
      let encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(
        of: "_", with: "/")
      guard
        let bytes = Data(
          base64Encoded: encoded + String(repeating: "=", count: (4 - encoded.count % 4) % 4)),
        b64(bytes) == value
      else { throw Failure.invalid }
      return bytes
    }
    static func hash(_ text: String) -> String { b64(Data(SHA256.hash(data: Data(text.utf8)))) }
    init(root: URL) throws {
      self.root = root
      let tag = Data("com.vanroojen.mac-relay.android.staging.v1".utf8)
      let query: [String: Any] = [
        kSecClass as String: kSecClassKey, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrApplicationTag as String: tag,
        kSecReturnRef as String: true,
      ]
      var ref: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &ref)
      if status == errSecItemNotFound {
        let attrs: [String: Any] = [
          kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 3072,
          kSecPrivateKeyAttrs as String: [
            kSecAttrApplicationTag as String: tag, kSecAttrIsPermanent as String: true,
            kSecAttrIsExtractable as String: false,
            kSecAttrLabel as String: "Mac Relay Android Staging",
          ] as [String: Any],
        ]
        guard let created = SecKeyCreateRandomKey(attrs as CFDictionary, nil) else {
          throw Failure.identity
        }
        key = created
      } else if status == errSecSuccess, let ref {
        key = ref as! SecKey
      } else {
        throw Failure.identity
      }
      guard let pub = SecKeyCopyPublicKey(key),
        let der = SecKeyCopyExternalRepresentation(pub, nil) as Data?
      else { throw Failure.identity }
      // PKCS#1 public key for Security.framework. Android wraps this in SubjectPublicKeyInfo.
      mac = Self.b64(der)
    }

    func sign(_ value: String) throws -> String {
      guard
        let sig = SecKeyCreateSignature(
          key, .rsaSignatureMessagePKCS1v15SHA256, Data(value.utf8) as CFData, nil)
      else { throw Failure.identity }
      return Self.b64(sig as Data)
    }
  }
#endif

#if os(macOS)
  extension AndroidBridge {
    static func nonce() -> String {
      UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    func post(_ op: String, _ body: String) async throws -> String {
      var request = URLRequest(
        url: URL(string: Self.origin + op)!, cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: 20)
      request.httpMethod = "POST"
      request.httpBody = Data(body.utf8)
      request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
      let domain = op == "ack" ? "saved" : op
      request.setValue(try sign(domain + "-v1." + body), forHTTPHeaderField: "X-Signature")
      let session = URLSession(configuration: .ephemeral)
      defer { session.finishTasksAndInvalidate() }
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, http.url == request.url else {
        throw Failure.invalid
      }
      guard [200, 204].contains(http.statusCode) else { throw Failure.refused(http.statusCode) }
      guard data.count <= 2_001_024, let text = String(data: data, encoding: .ascii) else {
        throw Failure.invalid
      }
      return text
    }

    func query(_ op: String, device: String? = nil) async throws -> String {
      let suffix = device.map { "." + $0 } ?? ""
      return try await post(
        op, String(Int(Date().timeIntervalSince1970)) + "." + Self.nonce() + suffix)
    }

    func begin() async throws -> Data {
      let body = mac + "." + Self.nonce() + "." + String(Int(Date().timeIntervalSince1970) + 300)
      _ = try await post("begin", body)
      try write(Data(body.utf8), to: root.appendingPathComponent("offer"))
      let qr = CIFilter(
        name: "CIQRCodeGenerator",
        parameters: [
          "inputMessage": Data(("macrelay-staging-v1." + body).utf8), "inputCorrectionLevel": "M",
        ])
      guard let output = qr?.outputImage else { throw Failure.invalid }
      let rect = output.extent.insetBy(dx: -5, dy: -5)
      let image = output.composited(over: CIImage(color: .white).cropped(to: rect)).transformed(
        by: CGAffineTransform(scaleX: 8, y: 8))
      guard let cg = CIContext().createCGImage(image, from: image.extent),
        let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
      else { throw Failure.invalid }
      return png
    }

    static func phoneKey(_ encoded: String) throws -> SecKey {
      let bytes = try decode(encoded)
      // DER SubjectPublicKeyInfo for 3072-bit RSA with the Android Keystore default exponent.
      let prefix = Data([
        0x30, 0x82, 0x01, 0xa2, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
        0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x8f, 0x00,
      ])
      let attrs =
        [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        as CFDictionary
      guard bytes.count == 422, bytes.starts(with: prefix),
        let pub = SecKeyCreateWithData(Data(bytes.dropFirst(prefix.count)) as CFData, attrs, nil),
        SecKeyGetBlockSize(pub) == 384
      else { throw Failure.invalid }
      return pub
    }

    func review() async throws -> (body: String, code: String) {
      let packet = try await query("review").components(separatedBy: "\n")
      let offer = try String(contentsOf: root.appendingPathComponent("offer"), encoding: .ascii)
        .components(separatedBy: ".")
      guard packet.count == 2, offer.count == 3, offer[0] == mac,
        Double(offer[2]) ?? 0 > Date().timeIntervalSince1970
      else { throw Failure.notPaired }
      let parts = packet[1].components(separatedBy: ".")
      guard parts.count == 2, parts[0] == offer[1],
        SecKeyVerifySignature(
          try Self.phoneKey(parts[1]), .rsaSignatureMessagePKCS1v15SHA256,
          Data(("claim-v1." + packet[1]).utf8) as CFData, try Self.decode(packet[0]) as CFData, nil)
      else { throw Failure.mismatch }
      return (packet[1], String(Self.hash(mac + "." + packet[1]).prefix(10)))
    }

    func approve(_ code: String, name: String = "Android phone") async throws {
      let claim = try await review()
      guard code == claim.code else { throw Failure.mismatch }
      let phone = String(claim.body.split(separator: ".")[1])
      let registry = PhoneRegistry(root: root)
      let existing = try registry.load()
      let grant =
        existing.first(where: { $0.publicKey == phone }) ?? PhoneGrant(publicKey: phone, name: name)
      guard existing.count < 12 || existing.contains(grant) else { throw Failure.invalid }
      _ = try await post("approve", claim.body)
      if !existing.contains(grant) { try registry.update(grant) }
    }

    private func write(_ data: Data, to url: URL) throws {
      let dir = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try data.write(to: url, options: .atomic)
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.synchronize()
      let fd = open(dir.path, O_RDONLY)
      guard fd >= 0 else { throw Failure.save }
      defer { close(fd) }
      guard fsync(fd) == 0 else { throw Failure.save }
    }

    private func openEnvelope(_ body: String) throws -> [String: Any] {
      let parts = body.components(separatedBy: ".")
      guard parts.count == 5, parts[0] == "eyJhbGciOiJSU0EtT0FFUC0yNTYiLCJlbmMiOiJBMjU2R0NNIn0",
        let aes = SecKeyCreateDecryptedData(
          key, .rsaEncryptionOAEPSHA256, try Self.decode(parts[1]) as CFData, nil) as Data?,
        aes.count == 32
      else { throw Failure.invalid }
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: Self.decode(parts[2])), ciphertext: Self.decode(parts[3]),
        tag: Self.decode(parts[4]))
      let plain = try AES.GCM.open(
        box, using: SymmetricKey(data: aes), authenticating: Data(parts[0].utf8))
      guard let event = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
        throw Failure.invalid
      }
      return event
    }

    func receive(from device: PhoneGrant, acknowledge: Bool = true) async throws -> String? {
      let phone = device.publicKey
      guard device.receiving, !device.intake.isEmpty else { return nil }
      let packet: String
      do {
        packet = try await query("pull", device: device.id)
      } catch Failure.refused(428) {
        _ = try Self.phoneKey(phone)
        let proof = [mac, phone, String(Int(Date().timeIntervalSince1970)), Self.nonce()].joined(
          separator: ".")
        _ = try await post("restore", proof)
        packet = try await query("pull", device: device.id)
      }
      if packet.isEmpty { return nil }
      let parts = packet.components(separatedBy: "\n")
      guard parts.count == 2 else { throw Failure.invalid }
      let id = Self.hash(parts[1])
      guard
        SecKeyVerifySignature(
          try Self.phoneKey(phone), .rsaSignatureMessagePKCS1v15SHA256,
          Data(("upload-v1." + id).utf8) as CFData, try Self.decode(parts[0]) as CFData, nil)
      else { throw Failure.mismatch }
      let event = try openEnvelope(parts[1])
      guard let source = event["source"] as? String, Self.sources.contains(source),

        let time = event["time"] as? Int64, (1..<4_102_444_800_000).contains(time)
      else { throw Failure.invalid }
      try Task.checkCancellation()
      guard let current = try PhoneRegistry(root: root).load().first(where: { $0.id == device.id }),
        current.receiving, current.intake.contains(source), device.intake.contains(source)
      else { throw Failure.denied }
      let dir = root.appendingPathComponent(source)
      var entry: [String: Any] = [
        "device": device.id, "time": time, "width": 0, "height": 0,
        "text": "",
      ]
      if source == "android_photos" {
        guard let encoded = event["jpeg"] as? String else { throw Failure.invalid }
        let jpeg = try Self.decode(encoded)
        guard jpeg.starts(with: [255, 216]),
          let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
          let width = props[kCGImagePropertyPixelWidth as String] as? Int,
          let height = props[kCGImagePropertyPixelHeight as String] as? Int,
          (1...1024).contains(width), (1...1024).contains(height)
        else { throw Failure.invalid }
        entry["width"] = width
        entry["height"] = height
        try write(jpeg, to: dir.appendingPathComponent(id + ".jpg"))
      } else {
        guard let text = event["text"] as? String, text.count <= 8192 else { throw Failure.invalid }
        entry["text"] = text
      }
      try write(
        JSONSerialization.data(withJSONObject: entry, options: .sortedKeys),
        to: dir.appendingPathComponent(id + ".json"))
      if acknowledge { _ = try await post("ack", id) }
      return source
    }
    static let sources: Set<String> = [
      "android_shared_text", "android_sms", "android_location", "android_photos", "android_activity",
    ]
  }
#endif
