#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-2.3.1}"
APP_NAME="${APP_NAME:-Mac Relay}"
APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
DMG_NAME="Mac-Relay-${VERSION}-arm64.dmg"
DMG_PATH="$ROOT_DIR/dist/${DMG_NAME}"
STAGE_DIR="$(mktemp -d)"

# Default to the local `imsg-notary` Keychain profile if present (set SKIP_NOTARY=1 to opt out)
if [[ "${SKIP_NOTARY:-0}" != "1" && -z "${NOTARY_PROFILE:-}" ]]; then
  if security find-generic-password -l "com.apple.gke.notary.tool.saved-creds.imsg-notary" >/dev/null 2>&1; then
    NOTARY_PROFILE="imsg-notary"
  fi
fi

trap 'rm -rf "$STAGE_DIR"' EXIT

echo "==> Building signed app bundle (v${VERSION})..."
VERSION="$VERSION" "$ROOT_DIR/scripts/build-app.sh"

echo "==> Staging DMG contents..."
mkdir -p "$ROOT_DIR/dist"
cp -R "$APP_BUNDLE" "$STAGE_DIR/"
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating ${DMG_PATH}..."
rm -f "$DMG_PATH"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGE_DIR" \
  -ov -format UDZO \
  "$DMG_PATH"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  SIGN_ID="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)}"
  if [[ -n "$SIGN_ID" ]]; then
    echo "==> Signing DMG with identity: $SIGN_ID"
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG_PATH"
  fi
  echo "==> Submitting to Apple notarytool (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG_PATH"
  echo "==> Notarized and stapled: $DMG_PATH"
else
  echo "==> DMG ready at: $DMG_PATH"
  echo "    (Optional: set NOTARY_PROFILE=<keychain-profile> to notarize & staple automatically.)"
fi
