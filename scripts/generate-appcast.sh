#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1000}"
FEED_ENV="staging"
LANE="stable"
CHANNEL_TAG=""
DMG_PATH=""
OUT_PATH=""
ENCLOSURE_URL=""
TAG=""
SIGN_UPDATE="${SIGN_UPDATE:-$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update}"

STAGING_PUBKEY_B64="o4kHyMdmSiw8f6Ggs1qFUhdv9XunTKP3elG+imkQcwU="
PROD_PUBKEY_B64="ho4YuHTqL+gEcM3loD2WP5fBx2/Xmb2WDPMbL+Rpgog="

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/generate-appcast.sh [options]

Options:
  --env <staging|prod>     Feed environment & Ed25519 key selection (default: staging)
  --channel <name>         stable (default) or development (signed preview feed)
  --dmg <path>             Path to stapled release DMG (default: dist/Mac-Relay-<version>-arm64.dmg)
  --version <ver>          Marketing version / sparkle:shortVersionString (default: 1.0.0)
  --build-number <int>     Numeric build / sparkle:version > 1 (default: 1000)
  --url <url>              Override enclosure URL
  --tag <tag>              Release tag for default prod URL (default: mac-relay-v<version>)
  --out <path>             Output XML path (default: dist/appcast.<env>.xml)
  -h, --help               Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --channel) [[ $# -ge 2 ]] || die "--channel requires a value"; LANE="$2"; shift 2 ;;
    --env) [[ $# -ge 2 ]] || die "--env requires a value"; FEED_ENV="$2"; shift 2 ;;
    --dmg) [[ $# -ge 2 ]] || die "--dmg requires a value"; DMG_PATH="$2"; shift 2 ;;
    --version) [[ $# -ge 2 ]] || die "--version requires a value"; VERSION="$2"; shift 2 ;;
    --build-number) [[ $# -ge 2 ]] || die "--build-number requires a value"; BUILD_NUMBER="$2"; shift 2 ;;
    --url) [[ $# -ge 2 ]] || die "--url requires a value"; ENCLOSURE_URL="$2"; shift 2 ;;
    --tag) [[ $# -ge 2 ]] || die "--tag requires a value"; TAG="$2"; shift 2 ;;
    --out) [[ $# -ge 2 ]] || die "--out requires a value"; OUT_PATH="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ "$FEED_ENV" == "staging" || "$FEED_ENV" == "prod" ]] || die "--env must be staging or prod"
if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || (( 10#$BUILD_NUMBER <= 1 )); then
  die "--build-number must be an integer > 1"
fi

case "$LANE" in
  stable)
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "stable requires a release version"
    ;;
  development)
    [[ "$FEED_ENV" == prod ]] || die "development updates require the installed app signing key"
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-dev\.[1-9][0-9]*$ ]] || die "expected X.Y.Z-dev.N"
    [[ -z "$OUT_PATH" ]] || [[ "$(basename "$OUT_PATH")" == appcast-development.xml ]] || die "wrong development feed path"
    OUT_PATH="${OUT_PATH:-$ROOT_DIR/dist/appcast-development.xml}"
    CHANNEL_TAG='<sparkle:channel>development</sparkle:channel>'
    ;;
  *) die "invalid release channel" ;;
esac

if [[ -z "$TAG" ]]; then
  TAG="mac-relay-v${VERSION}"
fi
if [[ -z "$DMG_PATH" ]]; then
  DMG_PATH="$ROOT_DIR/dist/Mac-Relay-${VERSION}-arm64.dmg"
fi
if [[ -z "$OUT_PATH" ]]; then
  OUT_PATH="$ROOT_DIR/dist/appcast.${FEED_ENV}.xml"
fi
[[ -f "$DMG_PATH" ]] || die "DMG not found at $DMG_PATH"
[[ -x "$SIGN_UPDATE" ]] || die "Sparkle sign_update not found at $SIGN_UPDATE"
command -v codex-bws >/dev/null 2>&1 || die "codex-bws is required to hydrate Sparkle EdDSA signing key"

DMG_BASENAME="$(basename "$DMG_PATH")"
DMG_LEN="$(stat -f '%z' "$DMG_PATH")"
DMG_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

if [[ "$FEED_ENV" == "staging" ]]; then
  KEY_NAME="SPARKLE_STAGING_EDDSA_KEY"
  EXPECTED_PUB_B64="$STAGING_PUBKEY_B64"
  CHANNEL_LINK="https://staging.mac-relay.com/appcast.xml"
  DEFAULT_URL="https://staging.mac-relay.com/downloads/${DMG_BASENAME}"
else
  KEY_NAME="SPARKLE_PROD_EDDSA_KEY"
  EXPECTED_PUB_B64="$PROD_PUBKEY_B64"
  CHANNEL_LINK="https://mac-relay.com/appcast.xml"
  if [[ "$LANE" == development ]]; then
    CHANNEL_LINK="https://raw.githubusercontent.com/tvanroo/imsg-relay/refs/heads/bark/development-feed/appcast-development.xml"
  fi
  DEFAULT_URL="https://github.com/tvanroo/imsg-relay/releases/download/${TAG}/${DMG_BASENAME}"
fi

ENCLOSURE_URL="${ENCLOSURE_URL:-$DEFAULT_URL}"

SIG_TMP="$(mktemp "${TMPDIR:-/tmp}/mac-relay-appcast-sig.XXXXXX")"
trap 'rm -f "$SIG_TMP"' EXIT

codex-bws run MacRelay -- bash -c '
  set -euo pipefail
  key_name="$1"
  sign_bin="$2"
  dmg_path="$3"
  out_sig="$4"
  key_val="${!key_name:-}"
  [[ -n "$key_val" ]] || { echo "Missing BSM key: $key_name" >&2; exit 1; }
  printf "%s\n" "$key_val" | "$sign_bin" --ed-key-file - -p "$dmg_path" > "$out_sig"
' _ "$KEY_NAME" "$SIGN_UPDATE" "$DMG_PATH" "$SIG_TMP"

SIG_B64="$(tr -d '[:space:]' < "$SIG_TMP")"
[[ -n "$SIG_B64" ]] || die "Empty Sparkle signature returned"

# Cryptographically verify generated Ed25519 signature against pinned public key.
swift -e '
import CryptoKit
import Foundation

let pubData = Data(base64Encoded: CommandLine.arguments[1])!
let sigData = Data(base64Encoded: CommandLine.arguments[2])!
let dmgData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
let pub = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
guard pub.isValidSignature(sigData, for: dmgData) else {
  fputs("error: Sparkle Ed25519 signature failed public-key verification\n", stderr)
  exit(1)
}
' "$EXPECTED_PUB_B64" "$SIG_B64" "$DMG_PATH"

mkdir -p "$(dirname "$OUT_PATH")"
cat > "$OUT_PATH" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Mac Relay</title>
    <link>${CHANNEL_LINK}</link>
    <description>Mac Relay release feed</description>
    <language>en</language>
    <item>
      <title>Version ${VERSION}</title>${CHANNEL_TAG}
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="${ENCLOSURE_URL}" length="${DMG_LEN}" type="application/octet-stream" sparkle:edSignature="${SIG_B64}" />
    </item>
  </channel>
</rss>
EOF

xmllint --noout "$OUT_PATH"

# Embed and verify Sparkle signed-feed signature (required when SURequireSignedFeed=true).
codex-bws run MacRelay -- bash -c '
  set -euo pipefail
  key_name="$1"
  sign_bin="$2"
  xml_path="$3"
  key_val="${!key_name:-}"
  [[ -n "$key_val" ]] || { echo "Missing BSM key: $key_name" >&2; exit 1; }
  printf "%s\n" "$key_val" | "$sign_bin" --ed-key-file - "$xml_path" >/dev/null
  printf "%s\n" "$key_val" | "$sign_bin" --verify --ed-key-file - "$xml_path" >/dev/null
' _ "$KEY_NAME" "$SIGN_UPDATE" "$OUT_PATH"

xmllint --noout "$OUT_PATH"
echo "Generated verified Sparkle signed appcast ($FEED_ENV): $OUT_PATH"
echo "  version=${VERSION} build=${BUILD_NUMBER} bytes=${DMG_LEN} sha256=${DMG_SHA}"
