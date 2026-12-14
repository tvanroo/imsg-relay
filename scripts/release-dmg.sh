#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1000}"
APP_NAME="${APP_NAME:-Mac Relay}"
BUNDLE_ID="${BUNDLE_ID:-com.mac-relay.app}"
SU_FEED_URL="${SU_FEED_URL:-https://mac-relay.com/appcast.xml}"
SU_PUBLIC_ED_KEY="${SU_PUBLIC_ED_KEY:-ho4YuHTqL+gEcM3loD2WP5fBx2/Xmb2WDPMbL+Rpgog=}"
REQUIRE_DEVELOPER_ID="${REQUIRE_DEVELOPER_ID:-1}"
EXPECTED_TEAM_ID="${EXPECTED_TEAM_ID:-J997PDPCC4}"
REQUIRE_NOTARY="${REQUIRE_NOTARY:-1}"
SKIP_NOTARY="${SKIP_NOTARY:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/release-dmg.sh [options]

Options (may also be set via environment variables):
  --version <ver>               Release version (default: 1.0.0)
  --build-number <int>          Numeric CFBundleVersion > 1 (default: 1000)
  --notary-profile <profile>    Keychain profile for xcrun notarytool
  --skip-notary                 Explicitly skip Apple notarization (sets SKIP_NOTARY=1)
  -h, --help                    Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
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
    --notary-profile)
      [[ $# -ge 2 ]] || die "--notary-profile requires a value"
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --skip-notary)
      SKIP_NOTARY="1"
      shift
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

[[ -n "$VERSION" ]] || die "VERSION cannot be empty"
if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || (( 10#$BUILD_NUMBER <= 1 )); then
  die "BUILD_NUMBER ($BUILD_NUMBER) must be an integer strictly greater than 1"
fi
[[ "$REQUIRE_DEVELOPER_ID" == "0" || "$REQUIRE_DEVELOPER_ID" == "1" ]] || die "REQUIRE_DEVELOPER_ID must be 0 or 1"
[[ "$REQUIRE_NOTARY" == "0" || "$REQUIRE_NOTARY" == "1" ]] || die "REQUIRE_NOTARY must be 0 or 1"
[[ "$SKIP_NOTARY" == "0" || "$SKIP_NOTARY" == "1" ]] || die "SKIP_NOTARY must be 0 or 1"

# Fail closed when notarization is required and NOTARY_PROFILE is empty (never silently skip)
if [[ "$SKIP_NOTARY" != "1" && -z "$NOTARY_PROFILE" ]]; then
  if [[ "$REQUIRE_NOTARY" == "1" ]]; then
    die "NOTARY_PROFILE is empty and SKIP_NOTARY!=1 (set NOTARY_PROFILE=<profile> or explicitly pass SKIP_NOTARY=1)"
  fi
fi

resolve_developer_id() {
  local requested="${CODESIGN_IDENTITY:-}"
  local found=""

  if [[ -n "$requested" ]]; then
    found="$requested"
  else
    found="$(security find-identity -v -p codesigning 2>/dev/null | grep -E "Developer ID Application:.*\(${EXPECTED_TEAM_ID}\)" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [[ -z "$found" ]]; then
      found="$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application:|Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    fi
  fi

  if [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
    [[ -n "$found" ]] || die "No Developer ID Application signing identity found for team ${EXPECTED_TEAM_ID}"
    [[ "$found" != "-" ]] || die "Ad-hoc signing (-) is refused when REQUIRE_DEVELOPER_ID=1"
    [[ "$found" == Developer\ ID\ Application:* ]] || die "Signing identity must start with 'Developer ID Application:' (got: $found)"
    [[ "$found" == *"(${EXPECTED_TEAM_ID})"* ]] || die "Signing identity team mismatch: expected (${EXPECTED_TEAM_ID}), got: $found"
  fi

  echo "$found"
}

SIGN_ID="$(resolve_developer_id)"

APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
DMG_NAME="Mac-Relay-${VERSION}-arm64.dmg"
DMG_PATH="$ROOT_DIR/dist/${DMG_NAME}"
STAGE_DIR="$(mktemp -d)"
DMG_STAGE="$STAGE_DIR/dmg"
MOUNT_DIR="$STAGE_DIR/mount"
APP_ZIP="$STAGE_DIR/${APP_NAME}-${VERSION}.zip"

cleanup() {
  if [[ -d "$MOUNT_DIR" ]] && mount | grep -Fq " on ${MOUNT_DIR} "; then
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet || true
  fi
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

echo "==> Building signed app bundle (v${VERSION}, build ${BUILD_NUMBER})..."
APP_NAME="$APP_NAME" \
VERSION="$VERSION" \
BUILD_NUMBER="$BUILD_NUMBER" \
BUNDLE_ID="$BUNDLE_ID" \
SU_FEED_URL="$SU_FEED_URL" \
SU_PUBLIC_ED_KEY="$SU_PUBLIC_ED_KEY" \
REQUIRE_DEVELOPER_ID="$REQUIRE_DEVELOPER_ID" \
EXPECTED_TEAM_ID="$EXPECTED_TEAM_ID" \
CODESIGN_IDENTITY="$SIGN_ID" \
  "$ROOT_DIR/scripts/build-app.sh"

if [[ "$SKIP_NOTARY" != "1" && -n "$NOTARY_PROFILE" ]]; then
  echo "==> Archiving and notarizing ${APP_NAME}.app before DMG assembly (profile: $NOTARY_PROFILE)..."
  ditto -c -k --keepParent "$APP_BUNDLE" "$APP_ZIP"
  xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_BUNDLE"

  echo "==> Verifying notarized and stapled app bundle before DMG assembly..."
  codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
  xcrun stapler validate "$APP_BUNDLE"
  spctl -a -vv -t execute "$APP_BUNDLE"
fi

echo "==> Staging DMG contents..."
mkdir -p "$ROOT_DIR/dist" "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/${APP_NAME}.app"
ln -s /Applications "$DMG_STAGE/Applications"

echo "==> Creating ${DMG_PATH}..."
rm -f "$DMG_PATH" "${DMG_PATH}.sha256"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGE" \
  -ov -format UDZO \
  "$DMG_PATH"

if [[ -n "$SIGN_ID" && "$SIGN_ID" != "-" ]]; then
  echo "==> Signing DMG with Developer ID identity: $SIGN_ID"
  codesign --force --timestamp --sign "$SIGN_ID" "$DMG_PATH"
elif [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
  die "Developer ID signing identity is required to sign ${DMG_PATH}"
fi

if [[ "$SKIP_NOTARY" != "1" && -n "$NOTARY_PROFILE" ]]; then
  echo "==> Submitting DMG to Apple notarytool (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG_PATH"

  echo "==> Verifying DMG signature, staple, and Gatekeeper assessment..."
  codesign --verify --strict "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  spctl -a -t open --context context:primary-signature -v "$DMG_PATH"

  echo "==> Mounting DMG read-only to verify contained app bundle..."
  mkdir -p "$MOUNT_DIR"
  hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_DIR" "$DMG_PATH"
  codesign --verify --deep --strict --verbose=2 "$MOUNT_DIR/${APP_NAME}.app"
  xcrun stapler validate "$MOUNT_DIR/${APP_NAME}.app"
  spctl -a -vv -t execute "$MOUNT_DIR/${APP_NAME}.app"
  hdiutil detach "$MOUNT_DIR" -quiet
else
  echo "==> Skipping notarization (SKIP_NOTARY=${SKIP_NOTARY}); DMG assembled at: $DMG_PATH"
fi

(cd "$(dirname "$DMG_PATH")" && shasum -a 256 "$(basename "$DMG_PATH")" > "$(basename "$DMG_PATH").sha256")
echo "==> DMG ready at: $DMG_PATH"
echo "==> SHA-256 manifest: ${DMG_PATH}.sha256"
cat "${DMG_PATH}.sha256"
