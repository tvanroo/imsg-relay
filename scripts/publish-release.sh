#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1000}"
HISTORIC_MAX_BUILD="${HISTORIC_MAX_BUILD:-1}"
TAG="${TAG:-}"
TARGET_SHA="${TARGET_SHA:-}"
REPO="${GITHUB_REPO:-tvanroo/mac-relay}"
MODE="${MODE:-verify-only}"
DRY_RUN="${DRY_RUN:-0}"
ALLOW_CREATE_TAG="${ALLOW_CREATE_TAG:-0}"
APP_NAME="${APP_NAME:-Mac Relay}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
EXPECTED_TEAM_ID="${EXPECTED_TEAM_ID:-J997PDPCC4}"
DMG_PATH="${DMG_PATH:-}"
DMG_EXPLICIT=0
NOTES="${RELEASE_NOTES:-}"

die() {
  echo "error: $*" >&2
  exit 1
}

lowercase() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

usage() {
  cat <<'EOF'
Usage: scripts/publish-release.sh [options]

Options:
  --version <ver>                      App short version (default: 1.0.0)
  --build-number <int>                 Build number > HISTORIC_MAX_BUILD (default: 1000)
  --tag <tag>                          App release tag (default: mac-relay-v<version>)
  --sha <git-sha>                      Expected commit SHA (required in publish-existing)
  --repo <owner/repo>                  GitHub target repo (default: tvanroo/mac-relay)
  --mode <verify-only|prepare|publish-existing>
                                       Execution mode (default: verify-only)
  --notary-profile <profile>           Keychain profile for Apple notarytool
  --dmg <path>                         Path to DMG artifact
  --notes <text>                       GitHub release notes
  --create-tag                         Allow creating remote tag at --sha if absent
  --dry-run                            Run local guard validation without GitHub or notarytool calls
  -h, --help                           Show this help text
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
    --tag)
      [[ $# -ge 2 ]] || die "--tag requires a value"
      TAG="$2"
      shift 2
      ;;
    --sha)
      [[ $# -ge 2 ]] || die "--sha requires a value"
      TARGET_SHA="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || die "--repo requires a value"
      REPO="$2"
      shift 2
      ;;
    --mode)
      [[ $# -ge 2 ]] || die "--mode requires a value"
      MODE="$2"
      shift 2
      ;;
    --notary-profile)
      [[ $# -ge 2 ]] || die "--notary-profile requires a value"
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --dmg)
      [[ $# -ge 2 ]] || die "--dmg requires a value"
      DMG_PATH="$2"
      DMG_EXPLICIT=1
      shift 2
      ;;
    --notes)
      [[ $# -ge 2 ]] || die "--notes requires a value"
      NOTES="$2"
      shift 2
      ;;
    --create-tag)
      ALLOW_CREATE_TAG=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --skip-notary)
      die "--skip-notary is forbidden for release publishing"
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

# Fail closed on skip-notary environment override
if [[ "${SKIP_NOTARY:-0}" == "1" ]]; then
  die "SKIP_NOTARY=1 is forbidden for release publishing"
fi

# Validate mode
case "$MODE" in
  verify-only|prepare|publish-existing)
    ;;
  *)
    die "invalid --mode '$MODE' (expected verify-only, prepare, or publish-existing)"
    ;;
esac

# Validate version
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  die "invalid --version '$VERSION' (expected semantic version such as 1.0.0)"
fi

# Default tag and DMG path after parsing --version
if [[ -z "$TAG" ]]; then
  TAG="mac-relay-v${VERSION}"
fi
if [[ -z "$DMG_PATH" ]]; then
  DMG_PATH="$ROOT_DIR/dist/Mac-Relay-${VERSION}-arm64.dmg"
fi
if [[ -z "$NOTES" ]]; then
  NOTES="Release ${TAG} (build ${BUILD_NUMBER}) of Mac Relay (signed & Apple-notarized macOS Apple Silicon DMG)."
fi

# Guard: Reject accidental upstream repositories
[[ -n "$REPO" ]] || die "--repo cannot be empty"
if ! [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  die "invalid --repo '$REPO' (expected <owner>/<repo>)"
fi
REPO_LOWER="$(lowercase "$REPO")"
case "$REPO_LOWER" in
  steipete/imsg|openclaw/imsg)
    die "refusing legacy upstream repository '$REPO' (expected tvanroo/mac-relay)"
    ;;
esac

# Guard: Reject legacy CLI / historical v* tags (v1.0.0, v1.*, v2.*, etc.)
if [[ "$TAG" =~ ^v[0-9] ]]; then
  die "refusing historical/legacy tag '$TAG' (app releases must use 'mac-relay-v<version>')"
fi
if ! [[ "$TAG" =~ ^mac-relay-v[0-9] ]]; then
  die "invalid app release tag '$TAG' (expected prefix 'mac-relay-v<version>')"
fi

# Guard: Build number must exceed HISTORIC_MAX_BUILD
if ! [[ "$HISTORIC_MAX_BUILD" =~ ^[0-9]+$ ]]; then
  die "HISTORIC_MAX_BUILD ($HISTORIC_MAX_BUILD) must be a non-negative integer"
fi
if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || (( 10#$BUILD_NUMBER <= 10#$HISTORIC_MAX_BUILD )); then
  die "BUILD_NUMBER ($BUILD_NUMBER) must be an integer strictly greater than HISTORIC_MAX_BUILD ($HISTORIC_MAX_BUILD)"
fi

# Guard: Require non-empty NOTARY_PROFILE
[[ -n "$NOTARY_PROFILE" ]] || die "NOTARY_PROFILE is required and cannot be empty"

# Guard: Require valid Developer ID Application signing identity matching EXPECTED_TEAM_ID
resolve_and_validate_signing_identity() {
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

  [[ -n "$found" ]] || die "No Developer ID Application signing identity found for team ${EXPECTED_TEAM_ID}"
  [[ "$found" != "-" ]] || die "Ad-hoc signing (-) is refused for release operations"
  [[ "$found" == Developer\ ID\ Application:* ]] || die "Signing identity must start with 'Developer ID Application:' (got: $found)"
  [[ "$found" == *"(${EXPECTED_TEAM_ID})"* ]] || die "Signing identity team mismatch: expected (${EXPECTED_TEAM_ID}), got: $found"

  echo "$found"
}

SIGN_ID="$(resolve_and_validate_signing_identity)"

# Guard: Validate commit SHA
HEAD_SHA="$(git rev-parse HEAD 2>/dev/null || true)"
RESOLVED_TARGET_SHA=""

if [[ -n "$TARGET_SHA" ]]; then
  if ! [[ "$TARGET_SHA" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
    die "invalid --sha '$TARGET_SHA' (expected 7-40 hex characters)"
  fi
  TARGET_SHA_LOWER="$(lowercase "$TARGET_SHA")"
  if [[ -n "$HEAD_SHA" ]]; then
    HEAD_SHA_LOWER="$(lowercase "$HEAD_SHA")"
    if (( ${#TARGET_SHA_LOWER} == 40 )); then
      if [[ "$HEAD_SHA_LOWER" != "$TARGET_SHA_LOWER" ]]; then
        die "HEAD ($HEAD_SHA) does not match --sha ($TARGET_SHA)"
      fi
      RESOLVED_TARGET_SHA="$HEAD_SHA_LOWER"
    else
      if [[ "$HEAD_SHA_LOWER" != "$TARGET_SHA_LOWER"* ]]; then
        die "HEAD ($HEAD_SHA) does not match --sha prefix ($TARGET_SHA)"
      fi
      RESOLVED_TARGET_SHA="$HEAD_SHA_LOWER"
    fi
  else
    RESOLVED_TARGET_SHA="$TARGET_SHA_LOWER"
  fi
elif [[ "$MODE" == "publish-existing" ]]; then
  die "--sha <git-sha> is required in publish-existing mode"
fi

verify_sha256_manifest() {
  local dmg="$1"
  local manifest="${dmg}.sha256"
  local expected actual

  [[ -f "$dmg" ]] || die "DMG artifact not found: $dmg"
  [[ -f "$manifest" ]] || die "SHA-256 manifest not found: $manifest"

  expected="$(awk '{print $1}' "$manifest" | head -n 1)"
  if ! [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die "invalid SHA-256 digest in manifest: $manifest"
  fi

  actual="$(shasum -a 256 "$dmg" | awk '{print $1}')"
  if [[ "$(lowercase "$expected")" != "$(lowercase "$actual")" ]]; then
    die "SHA-256 mismatch for $dmg (manifest: $expected, actual: $actual)"
  fi
}

verify_contained_app() {
  local dmg="$1"
  local mount_dir
  mount_dir="$(mktemp -d)"

  cleanup_mount() {
    # macOS reports /var as /private/var. Detach the mount we attached
    # directly, and only remove an empty directory after it is unmounted.
    hdiutil detach "$mount_dir" -quiet || die "could not detach verification disk"
    if [[ -d "$mount_dir" ]]; then
      rmdir "$mount_dir" || die "verification mount directory is not empty"
    fi
  }

  if ! hdiutil attach -readonly -nobrowse -mountpoint "$mount_dir" "$dmg"; then
    rmdir "$mount_dir" 2>/dev/null || true
    die "could not attach verification disk"
  fi
  if ! codesign --verify --deep --strict --verbose=2 "$mount_dir/${APP_NAME}.app"; then
    cleanup_mount
    die "contained app signature verification failed"
  fi
  local info="$mount_dir/${APP_NAME}.app/Contents/Info.plist"
  if [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" != "$VERSION" ||
        "$(plutil -extract CFBundleVersion raw -o - "$info")" != "$BUILD_NUMBER" ]]; then
    cleanup_mount
    die "contained app version or build does not match release"
  fi
  if ! xcrun stapler validate "$mount_dir/${APP_NAME}.app"; then
    cleanup_mount
    die "contained app stapler validation failed"
  fi
  if ! spctl -a -vv -t execute "$mount_dir/${APP_NAME}.app"; then
    cleanup_mount
    die "contained app Gatekeeper assessment failed"
  fi
  cleanup_mount
}

verify_dmg_artifact() {
  local dmg="$1"
  local check_online_tools="${2:-1}"

  verify_sha256_manifest "$dmg"
  codesign --verify --strict "$dmg"

  if [[ "$check_online_tools" == "1" ]]; then
    xcrun stapler validate "$dmg"
    spctl -a -t open --context context:primary-signature -v "$dmg"
    verify_contained_app "$dmg"
  fi
}

echo "==> Release guards verified:"
echo "    mode:           $MODE (dry-run=$DRY_RUN)"
echo "    repo:           $REPO"
echo "    tag:            $TAG"
echo "    version/build:  $VERSION ($BUILD_NUMBER > $HISTORIC_MAX_BUILD)"
echo "    notary profile: $NOTARY_PROFILE"
echo "    signing id:     $SIGN_ID"
if [[ -n "$RESOLVED_TARGET_SHA" ]]; then
  echo "    target sha:     $RESOLVED_TARGET_SHA"
fi

case "$MODE" in
  verify-only)
    if [[ "$DMG_EXPLICIT" == "1" || -f "$DMG_PATH" ]]; then
      echo "==> Verifying existing DMG artifact: $DMG_PATH"
      if [[ "$DRY_RUN" == "1" ]]; then
        verify_dmg_artifact "$DMG_PATH" 0
      else
        verify_dmg_artifact "$DMG_PATH" 1
      fi
    else
      echo "==> No DMG artifact present at $DMG_PATH; guard checks passed."
    fi
    ;;

  prepare)
    if [[ "$DRY_RUN" == "1" ]]; then
      echo "==> [dry-run] Would run release-dmg.sh with VERSION=$VERSION BUILD_NUMBER=$BUILD_NUMBER NOTARY_PROFILE=$NOTARY_PROFILE REQUIRE_DEVELOPER_ID=1 REQUIRE_NOTARY=1"
      exit 0
    fi
    echo "==> Running release-dmg.sh to build, sign, notarize, and verify ${DMG_PATH}..."
    VERSION="$VERSION" \
    BUILD_NUMBER="$BUILD_NUMBER" \
    APP_NAME="$APP_NAME" \
    NOTARY_PROFILE="$NOTARY_PROFILE" \
    REQUIRE_DEVELOPER_ID=1 \
    REQUIRE_NOTARY=1 \
    SKIP_NOTARY=0 \
    EXPECTED_TEAM_ID="$EXPECTED_TEAM_ID" \
    CODESIGN_IDENTITY="$SIGN_ID" \
      "$ROOT_DIR/scripts/release-dmg.sh"

    verify_sha256_manifest "$DMG_PATH"
    echo "==> Prepared release artifact cleanly: $DMG_PATH"
    ;;

  publish-existing)
    echo "==> Verifying existing DMG artifact before publishing: $DMG_PATH"
    if [[ "$DRY_RUN" == "1" ]]; then
      verify_dmg_artifact "$DMG_PATH" 0
      echo "==> [dry-run] Local guards and SHA-256/codesign checks passed for $TAG on $REPO (skipped remote GitHub & stapler/spctl checks)."
      exit 0
    fi

    verify_dmg_artifact "$DMG_PATH" 1

    # Fail closed if release already exists (no overwrite / no clobber)
    if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
      die "GitHub release '$TAG' already exists on '$REPO'; refusing to overwrite existing release or assets"
    fi

    # Verify remote tag points to expected commit SHA
    TAG_REFS="$(gh api "repos/${REPO}/git/matching-refs/tags/${TAG}" --jq '.[].ref')" \
      || die "could not check remote tags on '$REPO'"
    if grep -Fxq "refs/tags/${TAG}" <<< "$TAG_REFS"; then
      REMOTE_TAG_SHA="$(gh api "repos/${REPO}/commits/refs/tags/${TAG}" --jq '.sha')" \
        || die "could not resolve remote tag '$TAG' on '$REPO'"
      REMOTE_TAG_SHA_LOWER="$(lowercase "$REMOTE_TAG_SHA")"
      if [[ "$REMOTE_TAG_SHA_LOWER" != "$RESOLVED_TARGET_SHA" ]]; then
        die "remote tag '$TAG' on '$REPO' points to '$REMOTE_TAG_SHA', expected '$RESOLVED_TARGET_SHA'"
      fi
      echo "==> Verified remote tag '$TAG' points to $REMOTE_TAG_SHA"
    else
      if [[ "$ALLOW_CREATE_TAG" == "1" ]]; then
        REMOTE_COMMIT_SHA="$(gh api "repos/${REPO}/commits/${RESOLVED_TARGET_SHA}" --jq '.sha')" \
          || die "could not look up commit '$RESOLVED_TARGET_SHA' on '$REPO'"
        [[ "$(lowercase "$REMOTE_COMMIT_SHA")" == "$RESOLVED_TARGET_SHA" ]] \
          || die "commit '$RESOLVED_TARGET_SHA' was not found on remote '$REPO'"
        echo "==> Creating remote tag '$TAG' at verified commit $RESOLVED_TARGET_SHA..."
        gh api -X POST "repos/${REPO}/git/refs" \
          -f "ref=refs/tags/${TAG}" \
          -f "sha=${RESOLVED_TARGET_SHA}" >/dev/null
      else
        die "remote tag '$TAG' does not exist on '$REPO' (push verified tag pointing to $RESOLVED_TARGET_SHA first, or pass --create-tag)"
      fi
    fi

    echo "==> Creating immutable GitHub Release '${TAG}' on '${REPO}'..."
    release_flags=()
    if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      release_flags=(--prerelease --latest=false)
    fi
    gh release create ${release_flags[@]+"${release_flags[@]}"} "$TAG" "$DMG_PATH" "${DMG_PATH}.sha256" \
      -R "$REPO" \
      --verify-tag \
      --title "Mac Relay ${TAG} (macOS Apple Silicon)" \
      --notes "$NOTES"

    echo "==> Release ${TAG} published cleanly to ${REPO}!"
    ;;
esac
