#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="${APP_NAME:-Mac Relay}"
VERSION="${VERSION:-2.3.1}"
BUNDLE_ID="${BUNDLE_ID:-com.mac-relay.app}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building release arm64 binaries (IMsgRelayApp + imsg)..."
swift build -c release --arch arm64 --product IMsgRelayApp
swift build -c release --arch arm64 --product imsg

BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/IMsgRelayApp" "$MACOS_DIR/IMsgRelayApp"
cp "$BIN_DIR/imsg" "$MACOS_DIR/imsg"
chmod +x "$MACOS_DIR/IMsgRelayApp" "$MACOS_DIR/imsg"

if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Copy SwiftPM resource bundles (e.g. PhoneNumberKit_PhoneNumberKit.bundle, SQLite.swift_SQLite.bundle)
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  cp -R "$bundle" "$RESOURCES_DIR/"
done
shopt -u nullglob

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
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Mac Relay connects to local LAN servers and NAS shares (such as Immich or NFS/SMB destinations) to archive and sync your photos and backups.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>NSContactsUsageDescription</key>
  <string>Mac Relay reads your Apple Contacts to resolve names/emails on relayed messages, perform light 1-way enrichment to Google Contacts, and create optional contact backups.</string>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>Mac Relay reads your Apple Photos library to archive bit-exact originals, edits, and metadata sidecars to your configured destinations.</string>
</dict>
</plist>
EOF

# Discover Apple Developer signing identity if not explicitly provided
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep -E 'Developer ID Application|Apple Development' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing app bundle with identity: $SIGN_ID"
  codesign --force --deep --options runtime --entitlements "$ROOT_DIR/scripts/IMsgRelayApp.entitlements" --timestamp --sign "$SIGN_ID" "$APP_BUNDLE"
else
  echo "==> No Apple Developer signing identity found in keychain; using ad-hoc signature (-)."
  echo "    (Tip: pass CODESIGN_IDENTITY='Apple Development: ...' to sign with your Apple Developer cert.)"
  codesign --force --deep --entitlements "$ROOT_DIR/scripts/IMsgRelayApp.entitlements" --sign - "$APP_BUNDLE"
fi

echo "==> Done! App bundle ready at:"
echo "    $APP_BUNDLE"
echo "    CLI binary also bundled at:"
echo "    $MACOS_DIR/imsg"
