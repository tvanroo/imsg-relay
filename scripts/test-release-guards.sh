#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_SCRIPT="$ROOT_DIR/scripts/build-app.sh"
DMG_SCRIPT="$ROOT_DIR/scripts/release-dmg.sh"
PUBLISH_SCRIPT="$ROOT_DIR/scripts/publish-release.sh"
SIGN_UPDATE="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update"

TMP_DIR="$(mktemp -d)"
STUB_BIN="$TMP_DIR/bin"
mkdir -p "$STUB_BIN"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "PASS: $1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "FAIL: $1" >&2
}

expect_fail() {
  local name="$1"
  local expected_pattern="$2"
  shift 2

  local output=""
  local rc=0
  set +e
  output="$("$@" 2>&1)"
  rc=$?
  set -e

  if (( rc == 0 )); then
    fail "$name (expected non-zero exit, got 0; output: $output)"
    return
  fi

  if [[ -n "$expected_pattern" ]] && ! printf '%s\n' "$output" | grep -Eqi -- "$expected_pattern"; then
    fail "$name (expected pattern '$expected_pattern', got: $output)"
    return
  fi

  pass "$name"
}

expect_pass() {
  local name="$1"
  shift

  local output=""
  local rc=0
  set +e
  output="$("$@" 2>&1)"
  rc=$?
  set -e

  if (( rc != 0 )); then
    fail "$name (expected exit 0, got $rc; output: $output)"
    return
  fi

  pass "$name"
}

# Create deterministic stub binaries in $STUB_BIN so zero real GitHub/Apple calls occur
cat > "$STUB_BIN/security" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${STUB_SECURITY_MODE:-valid}" in
  valid)
    echo '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Test Org (J997PDPCC4)"'
    echo '     1 valid identities found'
    ;;
  wrong-team)
    echo '  1) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Developer ID Application: Wrong Org (ZZZZZZZZZZ)"'
    echo '     1 valid identities found'
    ;;
  apple-dev)
    echo '  1) CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC "Apple Development: Test User (J997PDPCC4)"'
    echo '     1 valid identities found'
    ;;
  empty)
    echo '     0 valid identities found'
    ;;
esac
EOF

cat > "$STUB_BIN/codesign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-dvv" ]]; then
  echo "Authority=Developer ID Application: Test Org (J997PDPCC4)" >&2
  echo "TeamIdentifier=J997PDPCC4" >&2
fi
exit 0
EOF

cat > "$STUB_BIN/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF

cat > "$STUB_BIN/spctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF

cat > "$STUB_BIN/hdiutil" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
shift || true
if [[ "$cmd" == "attach" ]]; then
  mount_point=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-mountpoint" ]]; then
      mount_point="${2:-}"
      shift 2
    else
      shift
    fi
  done
  if [[ -n "$mount_point" ]]; then
    contents="$mount_point/Mac Relay.app/Contents"
    mkdir -p "$contents"
    cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key><string>${STUB_APP_VERSION:-1.0.0}</string>
  <key>CFBundleVersion</key><string>${STUB_APP_BUILD:-1000}</string>
</dict></plist>
PLIST
  fi
elif [[ "$cmd" == "detach" ]]; then
  rm "$1/Mac Relay.app/Contents/Info.plist"
  rmdir "$1/Mac Relay.app/Contents" "$1/Mac Relay.app"
  printf '%s\n' "$1" >> "$MOUNT_LOG"
fi
exit 0
EOF

export MOUNT_LOG="$TMP_DIR/detached.log"
GH_LOG="$TMP_DIR/gh-calls.log"
cat > "$STUB_BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${GH_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$GH_LOG"
fi

if [[ "${1:-}" == "release" && "${2:-}" == "view" ]]; then
  if [[ "${STUB_GH_RELEASE_EXISTS:-0}" == "1" ]]; then
    echo '{"tagName":"mac-relay-v1.0.0"}'
    exit 0
  fi
  exit 1
fi

if [[ "${1:-}" == "api" ]]; then
  endpoint="${2:-}"
  if [[ "$endpoint" == *"/git/matching-refs/tags/"* ]]; then
    if [[ "${STUB_GH_ERROR:-0}" == 1 ]]; then
      echo '{"message":"API unavailable"}'
      exit 1
    fi
    echo "refs/tags/${endpoint##*/}-preview"
    if [[ -n "${STUB_GH_TAG_SHA:-}" ]]; then
      echo "refs/tags/${endpoint##*/}"
    fi
    exit 0
  fi
  if [[ "$endpoint" == *"/commits/"* ]]; then
    if [[ "${endpoint##*/}" == "${STUB_GH_COMMIT_SHA:-}" ]]; then
      echo "$STUB_GH_COMMIT_SHA"
      exit 0
    fi
    if [[ -n "${STUB_GH_TAG_SHA:-}" ]]; then
      echo "$STUB_GH_TAG_SHA"
      exit 0
    fi
    exit 1
  fi
  exit 0
fi

if [[ "${1:-}" == "release" && "${2:-}" == "create" ]]; then
  exit 0
fi

exit 0
EOF

chmod +x "$STUB_BIN"/*

TEST_PATH="$STUB_BIN:$PATH"
HEAD_SHA="$(git rev-parse HEAD)"

# 0. Static policy assertions
if grep -q -- '--clobber' "$PUBLISH_SCRIPT"; then
  fail "publish-release.sh must not contain --clobber"
else
  pass "publish-release.sh contains no --clobber"
fi

if grep -q -- 'TAG="v\${VERSION}"' "$PUBLISH_SCRIPT"; then
  fail "publish-release.sh must not default TAG to v\${VERSION}"
else
  pass "publish-release.sh does not default TAG to v\${VERSION}"
fi

# 1. Blocks legacy tags (v1.0.0, v2.*, v1.*) and non-app tags
expect_fail "blocks legacy tag v1.0.0" "historical/legacy tag" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --tag v1.0.0

expect_fail "blocks legacy tag v2.3.1" "historical/legacy tag" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --tag v2.3.1

expect_fail "blocks legacy tag v1.9.0" "historical/legacy tag" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --tag v1.9.0

expect_fail "blocks non-mac-relay tag" "invalid app release tag" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --tag release-1.0.0

# 2. Blocks build number <= 1 or non-numeric
expect_fail "blocks build number 1 in publish-release.sh" "BUILD_NUMBER" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --build-number 1

expect_fail "blocks build number 0 in publish-release.sh" "BUILD_NUMBER" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --build-number 0

expect_fail "blocks non-numeric build number in publish-release.sh" "BUILD_NUMBER" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --build-number abc

expect_fail "blocks build number 1 in build-app.sh without ALLOW_DEV_BUILD" "BUILD_NUMBER" \
  env PATH="$TEST_PATH" BUILD_NUMBER=1 \
  "$BUILD_SCRIPT"

expect_fail "blocks build number 1 in release-dmg.sh" "BUILD_NUMBER" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" BUILD_NUMBER=1 \
  "$DMG_SCRIPT"

# 3. Blocks empty NOTARY_PROFILE and skip-notary overrides
expect_fail "blocks empty NOTARY_PROFILE env in publish-release.sh" "NOTARY_PROFILE" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks empty --notary-profile flag in publish-release.sh" "NOTARY_PROFILE" \
  env PATH="$TEST_PATH" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --notary-profile ""

expect_fail "blocks SKIP_NOTARY=1 in publish-release.sh" "SKIP_NOTARY" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" SKIP_NOTARY=1 \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks --skip-notary flag in publish-release.sh" "skip-notary" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --skip-notary

expect_fail "blocks empty NOTARY_PROFILE in release-dmg.sh when SKIP_NOTARY!=1" "NOTARY_PROFILE" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="" SKIP_NOTARY=0 \
  "$DMG_SCRIPT"

# 4. Blocks wrong signing team / non-Developer-ID identity
expect_fail "blocks Apple Development identity in publish-release.sh" "Developer ID Application" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  CODESIGN_IDENTITY="Apple Development: Test User (J997PDPCC4)" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks ad-hoc (-) identity in publish-release.sh" "Ad-hoc" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  CODESIGN_IDENTITY="-" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks wrong team ID in publish-release.sh" "team mismatch" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  CODESIGN_IDENTITY="Developer ID Application: Wrong Org (ZZZZZZZZZZ)" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks keychain with only Apple Development identity" "Developer ID Application" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" STUB_SECURITY_MODE="apple-dev" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks keychain with wrong team Developer ID" "team mismatch" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" STUB_SECURITY_MODE="wrong-team" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks keychain with no signing identities" "No Developer ID Application" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" STUB_SECURITY_MODE="empty" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run

expect_fail "blocks Apple Development identity in build-app.sh when REQUIRE_DEVELOPER_ID=1" "Developer ID Application" \
  env PATH="$TEST_PATH" REQUIRE_DEVELOPER_ID=1 \
  CODESIGN_IDENTITY="Apple Development: Test User (J997PDPCC4)" \
  "$BUILD_SCRIPT"

# 5. Blocks accidental upstream repositories
expect_fail "blocks steipete/imsg repo" "upstream repository" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --repo steipete/imsg

expect_fail "blocks openclaw/imsg repo" "upstream repository" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --repo openclaw/imsg

# 6. Prepare synthetic DMG + valid manifest for SHA-256 and publish-existing tests
VALID_DMG="$TMP_DIR/Mac-Relay-1.0.0-arm64.dmg"
printf 'synthetic-mac-relay-dmg-payload-v1.0.0\n' > "$VALID_DMG"
(cd "$TMP_DIR" && shasum -a 256 "Mac-Relay-1.0.0-arm64.dmg" > "Mac-Relay-1.0.0-arm64.dmg.sha256")

# Read the synthetic bundle with the actual macOS plutil. Reject each wrong
# field independently, detach the fixture and never contact even the GitHub stub.
for mismatch in STUB_APP_VERSION=0.9.9 STUB_APP_BUILD=999; do
  : > "$GH_LOG"
  : > "$MOUNT_LOG"
  expect_fail "blocks contained app mismatch $mismatch" "contained app version or build does not match" \
    env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" GH_LOG="$GH_LOG" "$mismatch" \
    "$PUBLISH_SCRIPT" --mode publish-existing --version 1.0.0 --build-number 1000 \
    --sha "$HEAD_SHA" --dmg "$VALID_DMG"
  if [[ ! -s "$GH_LOG" && -s "$MOUNT_LOG" && ! -e "$(cat "$MOUNT_LOG")" ]]; then
    pass "cleans up before GitHub access on $mismatch"
  else
    fail "unexpected GitHub access or leftover verification mount on $mismatch"
  fi
done
: > "$MOUNT_LOG"

# Blocks missing / mismatched SHA
expect_fail "blocks wrong --sha vs HEAD" "does not match --sha" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --sha 0000000000000000000000000000000000000000

expect_fail "blocks publish-existing without --sha" "--sha <git-sha> is required" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode publish-existing --dmg "$VALID_DMG"

expect_fail "blocks publish-existing when remote tag points to wrong SHA" "points to" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" GH_LOG="$GH_LOG" \
  STUB_GH_RELEASE_EXISTS=0 STUB_GH_TAG_SHA="1111111111111111111111111111111111111111" \
  "$PUBLISH_SCRIPT" --mode publish-existing --sha "$HEAD_SHA" --dmg "$VALID_DMG"

expect_fail "blocks tag creation on failed refs lookup" "could not check remote tags" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" STUB_GH_ERROR=1 \
  "$PUBLISH_SCRIPT" --mode publish-existing --create-tag --sha "$HEAD_SHA" --dmg "$VALID_DMG"

: > "$GH_LOG"
expect_pass "allows a new verified tag when only a longer prefix match exists" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" GH_LOG="$GH_LOG" STUB_GH_COMMIT_SHA="$HEAD_SHA" \
  "$PUBLISH_SCRIPT" --mode publish-existing --create-tag --sha "$HEAD_SHA" --dmg "$VALID_DMG"
if grep -Fq "ref=refs/tags/mac-relay-v1.0.0 -f sha=$HEAD_SHA" "$GH_LOG"; then
  pass "creates only the new tag at the verified SHA"
else
  fail "expected exact tag creation"
fi

# 7. Blocks duplicate asset / existing release without --clobber
: > "$GH_LOG"
expect_fail "blocks existing release / duplicate asset without --clobber" "already exists" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" GH_LOG="$GH_LOG" \
  STUB_GH_RELEASE_EXISTS=1 STUB_GH_TAG_SHA="$HEAD_SHA" \
  "$PUBLISH_SCRIPT" --mode publish-existing --sha "$HEAD_SHA" --dmg "$VALID_DMG"

if grep -Eq 'release (create|upload)' "$GH_LOG"; then
  fail "gh release create/upload must not be called when release already exists"
else
  pass "no gh release create/upload invoked on duplicate release"
fi

# 8. Blocks tampered SHA-256 manifest
TAMPERED_DMG="$TMP_DIR/Tampered-1.0.0-arm64.dmg"
cp "$VALID_DMG" "$TAMPERED_DMG"
cp "${VALID_DMG}.sha256" "${TAMPERED_DMG}.sha256"
printf 'X' >> "$TAMPERED_DMG"

expect_fail "blocks tampered DMG failing SHA-256 manifest check" "SHA-256 mismatch" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --dmg "$TAMPERED_DMG"

MISSING_MANIFEST_DMG="$TMP_DIR/NoManifest-1.0.0-arm64.dmg"
cp "$VALID_DMG" "$MISSING_MANIFEST_DMG"
expect_fail "blocks DMG missing .sha256 manifest" "manifest not found" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --dmg "$MISSING_MANIFEST_DMG"

# 9. Blocks tampered Sparkle Ed25519 signature & tampered appcast.xml feed
if [[ ! -x "$SIGN_UPDATE" ]]; then
  fail "Sparkle sign_update tool missing at $SIGN_UPDATE"
else
  ED_KEY_FILE="$TMP_DIR/ephemeral-ed25519.key"
  head -c 32 /dev/urandom | base64 > "$ED_KEY_FILE"

  SPARKLE_ARCHIVE="$TMP_DIR/payload.dmg"
  printf 'sparkle-signed-payload-v1.0.0\n' > "$SPARKLE_ARCHIVE"
  ED_SIG="$("$SIGN_UPDATE" --ed-key-file "$ED_KEY_FILE" -p "$SPARKLE_ARCHIVE")"

  expect_pass "Sparkle sign_update verifies untampered archive" \
    "$SIGN_UPDATE" --verify --ed-key-file "$ED_KEY_FILE" "$SPARKLE_ARCHIVE" "$ED_SIG"

  printf '!' >> "$SPARKLE_ARCHIVE"
  expect_fail "Sparkle sign_update rejects tampered archive" "failed to pass signing verification" \
    "$SIGN_UPDATE" --verify --ed-key-file "$ED_KEY_FILE" "$SPARKLE_ARCHIVE" "$ED_SIG"

  APPCAST_XML="$TMP_DIR/appcast.xml"
  cat > "$APPCAST_XML" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Mac Relay</title>
    <item>
      <title>1.0.0</title>
      <sparkle:version>1000</sparkle:version>
      <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>
    </item>
  </channel>
</rss>
XML
  "$SIGN_UPDATE" --ed-key-file "$ED_KEY_FILE" --disable-signing-warning "$APPCAST_XML" >/dev/null
  expect_pass "Sparkle sign_update verifies untampered appcast.xml" \
    "$SIGN_UPDATE" --verify --ed-key-file "$ED_KEY_FILE" "$APPCAST_XML"

  sed -i '' 's|<sparkle:version>1000</sparkle:version>|<sparkle:version>9999</sparkle:version>|' "$APPCAST_XML"
  expect_fail "Sparkle sign_update rejects tampered appcast.xml" "failed to pass signing verification" \
    "$SIGN_UPDATE" --verify --ed-key-file "$ED_KEY_FILE" "$APPCAST_XML"
fi

# 10. Positive controls: verify-only --dry-run and publish-existing with valid stubs succeed
expect_pass "allows valid verify-only --dry-run invocation" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" \
  "$PUBLISH_SCRIPT" --mode verify-only --dry-run --version 1.0.0 --build-number 1000 \
  --tag mac-relay-v1.0.0 --repo tvanroo/mac-relay --sha "$HEAD_SHA"

: > "$GH_LOG"
expect_pass "allows valid publish-existing invocation with stubbed gh" \
  env PATH="$TEST_PATH" NOTARY_PROFILE="imsg-notary" GH_LOG="$GH_LOG" \
  STUB_GH_RELEASE_EXISTS=0 STUB_GH_TAG_SHA="$HEAD_SHA" \
  "$PUBLISH_SCRIPT" --mode publish-existing --version 1.0.0 --build-number 1000 \
  --tag mac-relay-v1.0.0 --repo tvanroo/mac-relay --sha "$HEAD_SHA" --dmg "$VALID_DMG"

if grep -q 'release create mac-relay-v1.0.0' "$GH_LOG" && ! grep -q -- '--clobber' "$GH_LOG"; then
  pass "gh release create invoked cleanly without --clobber"
else
  fail "unexpected gh release create invocation in log: $(cat "$GH_LOG")"
fi

echo ""
if [[ -s "$MOUNT_LOG" ]] && ! grep -Fq 'rm -rf "$mount_dir"' "$PUBLISH_SCRIPT"; then
  pass "detaches verification mount without relying on mount path text or recursive deletion"
else
  fail "verification mount cleanup"
fi
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
