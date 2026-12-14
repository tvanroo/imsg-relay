#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SIGN_UPDATE="${SIGN_UPDATE:-$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update}"
STAGING_PUBKEY_B64="o4kHyMdmSiw8f6Ggs1qFUhdv9XunTKP3elG+imkQcwU="

die() {
  echo "error: $*" >&2
  exit 1
}

[[ -x "$SIGN_UPDATE" ]] || die "Sparkle sign_update binary not found at $SIGN_UPDATE (run swift package resolve first)"
command -v codex-bws >/dev/null 2>&1 || die "codex-bws is required for Sparkle staging key injection"
command -v swift >/dev/null 2>&1 || die "swift is required to verify Ed25519 appcast signatures"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-relay-appcast-test.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

DUMMY_DMG="$WORK_DIR/Mac-Relay-1.0.0-arm64.dmg"
TAMPERED_DMG="$WORK_DIR/Mac-Relay-1.0.0-arm64-tampered.dmg"
APPCAST_XML="$WORK_DIR/appcast.xml"
SIG_FILE="$WORK_DIR/signature.txt"

python3 - <<'PY' "$DUMMY_DMG" "$TAMPERED_DMG"
import pathlib, sys
src = pathlib.Path(sys.argv[1])
tampered = pathlib.Path(sys.argv[2])
payload = b"MacRelay-Staging-DMG-Fixture-v1.0.0-" * 64
src.write_bytes(payload)
tampered.write_bytes(payload[:-1] + b"X")
PY

DMG_LEN="$(stat -f '%z' "$DUMMY_DMG")"

codex-bws run MacRelay -- bash -c '
  set -euo pipefail
  [[ -n "${SPARKLE_STAGING_EDDSA_KEY:-}" ]] || { echo "SPARKLE_STAGING_EDDSA_KEY unset" >&2; exit 1; }
  printf "%s\n" "$SPARKLE_STAGING_EDDSA_KEY" | "$1" --ed-key-file - -p "$2" > "$3"
' _ "$SIGN_UPDATE" "$DUMMY_DMG" "$SIG_FILE"

SIG_B64="$(tr -d '[:space:]' < "$SIG_FILE")"
[[ -n "$SIG_B64" ]] || die "Empty Sparkle signature generated"

cat > "$APPCAST_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Mac Relay Staging Appcast</title>
    <link>https://staging.mac-relay.com/appcast.xml</link>
    <item>
      <title>Version 1.0.0</title>
      <sparkle:version>1000</sparkle:version>
      <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>
      <enclosure url="https://staging.mac-relay.com/downloads/Mac-Relay-1.0.0-arm64.dmg" length="${DMG_LEN}" type="application/octet-stream" sparkle:edSignature="${SIG_B64}" />
    </item>
  </channel>
</rss>
EOF

# Verify signature against embedded staging public key using CryptoKit and ensure tampered bytes fail.
swift -e '
import CryptoKit
import Foundation

let args = CommandLine.arguments
let pubB64 = args[1]
let dmgPath = args[2]
let tamperedPath = args[3]
let sigB64 = args[4]

guard let pubRaw = Data(base64Encoded: pubB64),
  let sigRaw = Data(base64Encoded: sigB64)
else {
  fputs("Invalid base64 encoding\n", stderr)
  exit(1)
}
let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubRaw)
let dmgData = try Data(contentsOf: URL(fileURLWithPath: dmgPath))
let tamperedData = try Data(contentsOf: URL(fileURLWithPath: tamperedPath))

guard pubKey.isValidSignature(sigRaw, for: dmgData) else {
  fputs("Valid staging DMG signature failed verification\n", stderr)
  exit(1)
}
guard !pubKey.isValidSignature(sigRaw, for: tamperedData) else {
  fputs("Tampered DMG unexpectedly verified\n", stderr)
  exit(1)
}
print("Sparkle offline staging appcast signature & tamper rejection PASSED")
' "$STAGING_PUBKEY_B64" "$DUMMY_DMG" "$TAMPERED_DMG" "$SIG_B64"

grep -q 'sparkle:version>1000</sparkle:version>' "$APPCAST_XML"
grep -q 'sparkle:edSignature=' "$APPCAST_XML"
echo "Sparkle appcast self-test passed (feed XML generated + Ed25519 verified)."
