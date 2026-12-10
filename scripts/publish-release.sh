#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${1:-${VERSION:-1.0.6}}"
TAG="v${VERSION}"
REPO="${GITHUB_REPO:-tvanroo/imsg-relay}"
DMG_PATH="$ROOT_DIR/dist/iMsg-Relay-${VERSION}-arm64.dmg"
NOTES="${RELEASE_NOTES:-Release ${TAG} of iMsg Relay (signed & Apple-notarized macOS Apple Silicon DMG).}"

echo "==> 1/3 Building, signing, notarizing, and stapling ${TAG}..."
VERSION="$VERSION" NOTARY_PROFILE="${NOTARY_PROFILE:-imsg-notary}" "$ROOT_DIR/scripts/release-dmg.sh"

echo "==> 2/3 Verifying staple & Gatekeeper assessment..."
xcrun stapler validate "$DMG_PATH"
spctl -a -t open --context context:primary-signature -v "$DMG_PATH"

echo "==> 3/3 Publishing ${TAG} to GitHub Releases (${REPO})..."
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" "$DMG_PATH" -R "$REPO" --clobber
else
  gh release create "$TAG" "$DMG_PATH" -R "$REPO" \
    --title "iMsg Relay ${TAG} (macOS Apple Silicon)" \
    --notes "$NOTES"
fi

echo "==> Release ${TAG} published cleanly!"
