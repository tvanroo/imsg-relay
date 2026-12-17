#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="${APP_NAME:-Mac Relay}"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1000}"
ALLOW_DEV_BUILD="${ALLOW_DEV_BUILD:-0}"
BUNDLE_ID="${BUNDLE_ID:-com.mac-relay.app}"
SU_FEED_URL="${SU_FEED_URL:-https://mac-relay.com/appcast.xml}"
SU_PUBLIC_ED_KEY="${SU_PUBLIC_ED_KEY:-ho4YuHTqL+gEcM3loD2WP5fBx2/Xmb2WDPMbL+Rpgog=}"
REQUIRE_DEVELOPER_ID="${REQUIRE_DEVELOPER_ID:-0}"
EXPECTED_TEAM_ID="${EXPECTED_TEAM_ID:-J997PDPCC4}"

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/build-app.sh [options]

Options (may also be set via environment variables):
  --app-name <name>             App display name (default: "Mac Relay")
  --version <ver>               CFBundleShortVersionString (default: 1.0.0)
  --build-number <int>          CFBundleVersion integer > 1 (default: 1000)
  --bundle-id <id>              CFBundleIdentifier (default: com.mac-relay.app)
  --su-feed-url <url>           Sparkle SUFeedURL (default: https://mac-relay.com/appcast.xml)
  --su-public-ed-key <key>      Sparkle SUPublicEDKey
  --require-developer-id [0|1]  Require Developer ID Application cert (default: 0)
  --allow-dev-build [0|1]       Allow BUILD_NUMBER == 1 for unit tests (default: 0)
  --expected-team-id <id>       Expected Apple Developer Team ID (default: J997PDPCC4)
  -h, --help                    Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-name)
      [[ $# -ge 2 ]] || die "--app-name requires a value"
      APP_NAME="$2"
      shift 2
      ;;
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 ]] || die "--build-number requires a value"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --bundle-id)
      [[ $# -ge 2 ]] || die "--bundle-id requires a value"
      BUNDLE_ID="$2"
      shift 2
      ;;
    --su-feed-url)
      [[ $# -ge 2 ]] || die "--su-feed-url requires a value"
      SU_FEED_URL="$2"
      shift 2
      ;;
    --su-public-ed-key)
      [[ $# -ge 2 ]] || die "--su-public-ed-key requires a value"
      SU_PUBLIC_ED_KEY="$2"
      shift 2
      ;;
    --require-developer-id)
      if [[ $# -ge 2 && ( "$2" == "0" || "$2" == "1" ) ]]; then
        REQUIRE_DEVELOPER_ID="$2"
        shift 2
      else
        REQUIRE_DEVELOPER_ID="1"
        shift
      fi
      ;;
    --allow-dev-build)
      if [[ $# -ge 2 && ( "$2" == "0" || "$2" == "1" ) ]]; then
        ALLOW_DEV_BUILD="$2"
        shift 2
      else
        ALLOW_DEV_BUILD="1"
        shift
      fi
      ;;
    --expected-team-id)
      [[ $# -ge 2 ]] || die "--expected-team-id requires a value"
      EXPECTED_TEAM_ID="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n "$APP_NAME" ]] || die "APP_NAME cannot be empty"
[[ -n "$VERSION" ]] || die "VERSION cannot be empty"
[[ -n "$BUNDLE_ID" ]] || die "BUNDLE_ID cannot be empty"
[[ -n "$SU_FEED_URL" ]] || die "SU_FEED_URL cannot be empty"
[[ -n "$SU_PUBLIC_ED_KEY" ]] || die "SU_PUBLIC_ED_KEY cannot be empty"
[[ "$REQUIRE_DEVELOPER_ID" == "0" || "$REQUIRE_DEVELOPER_ID" == "1" ]] || die "REQUIRE_DEVELOPER_ID must be 0 or 1"
[[ "$ALLOW_DEV_BUILD" == "0" || "$ALLOW_DEV_BUILD" == "1" ]] || die "ALLOW_DEV_BUILD must be 0 or 1"

if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  die "BUILD_NUMBER ($BUILD_NUMBER) must be a positive integer"
fi

if [[ "$ALLOW_DEV_BUILD" == "1" ]]; then
  if (( 10#$BUILD_NUMBER < 1 )); then
    die "BUILD_NUMBER ($BUILD_NUMBER) must be >= 1 even when ALLOW_DEV_BUILD=1"
  fi
else
  if (( 10#$BUILD_NUMBER <= 1 )); then
    die "BUILD_NUMBER ($BUILD_NUMBER) must be strictly greater than historic build 1 (set ALLOW_DEV_BUILD=1 only for local tests)"
  fi
fi

resolve_signing_identity() {
  local requested="${CODESIGN_IDENTITY:-}"
  local found=""

  if [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
    [[ -n "$EXPECTED_TEAM_ID" ]] || die "EXPECTED_TEAM_ID cannot be empty when REQUIRE_DEVELOPER_ID=1"
    if [[ -n "$requested" ]]; then
      found="$requested"
    else
      found="$(security find-identity -v -p codesigning 2>/dev/null | grep -E "Developer ID Application:.*\(${EXPECTED_TEAM_ID}\)" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      if [[ -z "$found" ]]; then
        found="$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application:|Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
    fi

    [[ -n "$found" ]] || die "No Developer ID Application signing identity found for team ${EXPECTED_TEAM_ID}"
    [[ "$found" != "-" ]] || die "Ad-hoc signing (-) is refused when REQUIRE_DEVELOPER_ID=1"
    [[ "$found" == Developer\ ID\ Application:* ]] || die "Signing identity must start with 'Developer ID Application:' (got: $found)"
    [[ "$found" == *"(${EXPECTED_TEAM_ID})"* ]] || die "Signing identity team mismatch: expected (${EXPECTED_TEAM_ID}), got: $found"
    echo "$found"
    return
  fi

  if [[ -n "$requested" ]]; then
    echo "$requested"
    return
  fi

  found="$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application|Apple Development' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
  if [[ -n "$found" ]]; then
    echo "$found"
  else
    echo "-"
  fi
}

SIGN_ID="$(resolve_signing_identity)"

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
ENTITLEMENTS_PATH="$ROOT_DIR/scripts/IMsgRelayApp.entitlements"

echo "==> Building release arm64 binaries (IMsgRelayApp + imsg)..."
swift build -c release --arch arm64 --product IMsgRelayApp
swift build -c release --arch arm64 --product imsg

# SwiftPM resolves the pinned sources and links the matching interface.
# Ship only the rebuilt framework with the installer wait fix.
SPARKLE_WORK="$(mktemp -d "$ROOT_DIR/.build/relay-sparkle.XXXXXXXX")"
trap 'rm -rf -- "$SPARKLE_WORK"' EXIT
SPARKLE_FRAMEWORK_SRC="$("$ROOT_DIR/scripts/build-sparkle.sh" "$SPARKLE_WORK")"
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

echo "==> Assembling ${APP_BUNDLE} (version ${VERSION}, build ${BUILD_NUMBER})..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/IMsgRelayApp" "$MACOS_DIR/IMsgRelayApp"
cp "$BIN_DIR/imsg" "$MACOS_DIR/imsg"
chmod +x "$MACOS_DIR/IMsgRelayApp" "$MACOS_DIR/imsg"

# Only a reviewed manifest may enable an optional local model. No model weights ship in the app.
if [[ -f "$ROOT_DIR/Resources/VoicemailModel.json" ]]; then
  cp "$ROOT_DIR/Resources/VoicemailModel.json" "$RESOURCES_DIR/VoicemailModel.json"
fi

if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Copy SwiftPM resource bundles (e.g. PhoneNumberKit_PhoneNumberKit.bundle, SQLite.swift_SQLite.bundle)
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  cp -R "$bundle" "$RESOURCES_DIR/"
done
shopt -u nullglob

# Embed Sparkle.framework and ensure @executable_path/../Frameworks rpath
if [[ -d "$SPARKLE_FRAMEWORK_SRC" ]]; then
  echo "==> Embedding Sparkle.framework..."
  mkdir -p "$FRAMEWORKS_DIR"
  cp -R "$SPARKLE_FRAMEWORK_SRC" "$FRAMEWORKS_DIR/Sparkle.framework"
elif otool -L "$MACOS_DIR/IMsgRelayApp" 2>/dev/null | grep -q "Sparkle.framework"; then
  die "IMsgRelayApp links Sparkle.framework but $SPARKLE_FRAMEWORK_SRC does not exist"
fi

if ! otool -l "$MACOS_DIR/IMsgRelayApp" | grep -Fq "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/IMsgRelayApp"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>IMsgRelayApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>com.mac-relay.url</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>mac-relay</string>
      </array>
    </dict>
  </array>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>SUFeedURL</key>
  <string>${SU_FEED_URL}</string>
  <key>SUPublicEDKey</key>
  <string>${SU_PUBLIC_ED_KEY}</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SURequireSignedFeed</key>
  <true/>
  <key>SUVerifyUpdateBeforeExtraction</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Mac Relay connects to local LAN servers and NAS shares (such as Immich or NFS/SMB destinations) to archive and sync your photos and backups.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>NSContactsUsageDescription</key>
  <string>Mac Relay reads contacts for names in Messages, backups and Google sync. Approved assistants can only read contacts. Two-way sync can add or update contacts on this Mac.</string>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>Mac Relay reads photos and videos for backups and searches. Approved assistants can only read. Syncing from Immich can add photos, videos and albums or update photo details.</string>
</dict>
</plist>
EOF

plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

sign_inner() {
  local target="$1"
  if [[ "$SIGN_ID" == "-" ]]; then
    codesign --force --sign - "$target"
  else
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$target"
  fi
}

sign_with_entitlements() {
  local target="$1"
  if [[ "$SIGN_ID" == "-" ]]; then
    codesign --force --entitlements "$ENTITLEMENTS_PATH" --sign - "$target"
  else
    codesign --force --options runtime --entitlements "$ENTITLEMENTS_PATH" --timestamp --sign "$SIGN_ID" "$target"
  fi
}

if [[ "$SIGN_ID" == "-" ]]; then
  echo "==> No Apple Developer signing identity found in keychain; using inside-out ad-hoc signature (-)."
  echo "    (Tip: pass CODESIGN_IDENTITY='Developer ID Application: ...' or REQUIRE_DEVELOPER_ID=1 for release builds.)"
else
  echo "==> Signing app bundle inside-out with identity: $SIGN_ID"
fi

# 1. Sign nested Sparkle components inside-out (never use --deep on outer bundle)
EMBEDDED_SPARKLE="$FRAMEWORKS_DIR/Sparkle.framework"
if [[ -d "$EMBEDDED_SPARKLE" ]]; then
  "$ROOT_DIR/scripts/verify-sparkle-launcher.sh" "$EMBEDDED_SPARKLE"
  SPARKLE_B="$EMBEDDED_SPARKLE/Versions/B"
  for nested_path in \
    "$SPARKLE_B/XPCServices/Downloader.xpc" \
    "$SPARKLE_B/XPCServices/Installer.xpc" \
    "$SPARKLE_B/Autoupdate" \
    "$SPARKLE_B/Updater.app" \
    "$EMBEDDED_SPARKLE"; do
    if [[ -e "$nested_path" ]]; then
      sign_inner "$nested_path"
    fi
  done
fi

# 2. Sign bundled imsg CLI binary
sign_inner "$MACOS_DIR/imsg"

# 3. Sign main executable and outer .app bundle (without --deep)
sign_with_entitlements "$MACOS_DIR/IMsgRelayApp"
sign_with_entitlements "$APP_BUNDLE"

# 4. Strict deep verification of the final bundle
echo "==> Verifying app bundle signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

if [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
  CODESIGN_INFO="$(codesign -dvv "$APP_BUNDLE" 2>&1)"
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -Fq "TeamIdentifier=${EXPECTED_TEAM_ID}"; then
    die "Signed app bundle TeamIdentifier does not match ${EXPECTED_TEAM_ID}"
  fi
fi

echo "==> Done! App bundle ready at:"
echo "    $APP_BUNDLE"
echo "    CLI binary also bundled at:"
echo "    $MACOS_DIR/imsg"
