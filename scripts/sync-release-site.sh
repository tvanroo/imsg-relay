#!/usr/bin/env bash
set -euo pipefail

# Syncs a notarized Mac Relay DMG release (version, build, sha256) into mac-relay-platform:
#   - site/public/appcast.xml (EdDSA-signed Sparkle feed)
#   - site/src/data/site.ts (DOWNLOAD_DMG_URL, RELEASE_TAG, DMG_SHA256_STATUS.version & .digest)
#   - release/Casks/mac-relay.rb (version & sha256)
#   - Rebuilds & deploys mac-relay.com to Cloudflare Pages
#   - Verifies live /appcast.xml and /download/ match the exact version and SHA-256

VERSION="${1:?Usage: $0 <version> <build-number> [dmg-path]}"
BUILD_NUMBER="${2:?Usage: $0 <version> <build-number> [dmg-path]}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DMG="${3:-${ROOT_DIR}/dist/Mac-Relay-${VERSION}-arm64.dmg}"
PLATFORM_DIR="${PLATFORM_DIR:-/Users/toby/Sync/GitSync/GitHub/mac-relay-platform}"

[[ -f "$DMG" ]] || { echo "error: DMG not found: $DMG" >&2; exit 1; }
DMG_SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
echo "==> Syncing Mac Relay v${VERSION} (build ${BUILD_NUMBER}, sha256=${DMG_SHA256})"

codex-bws run MacRelay -- bash -lc "
  set -euo pipefail
  cd \"${ROOT_DIR}\"
  SPARKLE_PRIVATE_KEY=\"\$SPARKLE_PROD_EDDSA_KEY\" ./scripts/generate-appcast.sh \
    --env prod \
    --dmg \"${DMG}\" \
    --version \"${VERSION}\" \
    --build-number \"${BUILD_NUMBER}\" \
    --out \"${PLATFORM_DIR}/site/public/appcast.xml\"
"

python3 - "$PLATFORM_DIR" "$VERSION" "$DMG_SHA256" <<'PY'
import re, sys, pathlib
pdir, ver, sha = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]

site_ts = pdir / "site/src/data/site.ts"
txt = site_ts.read_text()
txt = re.sub(r'mac-relay-v[0-9]+\.[0-9]+\.[0-9]+', f'mac-relay-v{ver}', txt)
txt = re.sub(r'Mac-Relay-[0-9]+\.[0-9]+\.[0-9]+-arm64\.dmg', f'Mac-Relay-{ver}-arm64.dmg', txt)
txt = re.sub(
    r"(export const DMG_SHA256_STATUS = \{\s*version:\s*')[0-9]+\.[0-9]+\.[0-9]+(',\s*digest:\s*')[0-9a-f]{64}(')",
    rf"\g<1>{ver}\g<2>{sha}\g<3>",
    txt,
)
site_ts.write_text(txt)

assert f"version: '{ver}'" in txt, "Failed to update DMG_SHA256_STATUS.version"
assert f"digest: '{sha}'" in txt, "Failed to update DMG_SHA256_STATUS.digest"

cask = pdir / "release/Casks/mac-relay.rb"
if cask.exists():
    ct = cask.read_text()
    ct = re.sub(r'version\s+"[0-9]+\.[0-9]+\.[0-9]+"', f'version "{ver}"', ct)
    ct = re.sub(r'sha256\s+"[0-9a-f]{64}"', f'sha256 "{sha}"', ct)
    cask.write_text(ct)
PY

cd "$PLATFORM_DIR/site"
codex-bws run MacRelay -- bash -lc '
  set -euo pipefail
  export CLOUDFLARE_ACCOUNT_ID="3a359dd3611349a9e983df912ea26b21"
  export CLOUDFLARE_API_TOKEN="$CLOUDFLARE_MAC_RELAY_API_TOKEN"
  export PUBLIC_TURNSTILE_SITE_KEY="$PROD_TURNSTILE_SITE_KEY"
  npm run build
  npx --yes wrangler pages deploy dist --project-name mac-relay-site --branch main --commit-dirty=true
'

cd "$PLATFORM_DIR"
git add site/public/appcast.xml site/src/data/site.ts release/Casks/mac-relay.rb
if ! git diff --cached --quiet; then
  git commit -m "chore: sync Mac Relay v${VERSION} version, SHA-256, signed appcast, and cask"
  git push origin main
fi

echo "==> Verifying live mac-relay.com/download/ and /appcast.xml..."
curl -fsS https://mac-relay.com/download/ | grep -q "${DMG_SHA256}" && echo "OK: /download/ has exact SHA-256 ${DMG_SHA256}"
curl -fsS https://mac-relay.com/download/ | grep -q "Mac-Relay-${VERSION}-arm64.dmg" && echo "OK: /download/ has v${VERSION} DMG link"
curl -fsS https://mac-relay.com/appcast.xml | grep -q "<sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>" && echo "OK: /appcast.xml has v${VERSION}"
