#!/usr/bin/env bash
# Build the pinned Sparkle sources without modifying SwiftPM's checkout.
# The caller owns the temporary build directory and removes it after embedding.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
source_dir="$root/.build/checkouts/Sparkle"
pin=bef2743ccad93e1c04e70c44cd80252d90d2637f
if [[ "$(git -C "$source_dir" rev-parse HEAD)" != "$pin" ]] || ! grep -Fq "$pin" Package.resolved; then
  echo "Review the installer job fix before updating Sparkle 2.11.0." >&2
  exit 1
fi
work="${1:?Pass an empty, absolute build directory}"
mkdir "$work/source"
export GIT_CEILING_DIRECTORIES="$work"
git -C "$source_dir" archive "$pin" | tar -x -C "$work/source"
cd "$work/source"
# The user and system installer and progress jobs used to wait forever on
# launchd's bootout acknowledgement on the GUI thread. Submit the removal
# without waiting. ServiceManagement still reserves the label. A conflicting
# submission follows Sparkle's own failure path instead of starting a duplicate.
launcher=InstallerLauncher/SUInstallerLauncher.m
call='SMJobRemove(domain, (__bridge CFStringRef)(label), auth, true, &removeError)'
[[ $(grep -Fc "$call" "$launcher") == 2 ]] || exit 1
sed -i '' '/SMJobRemove(domain,/s/auth, true, /auth, false, /' "$launcher"
[[ $(grep -Fc 'SMJobRemove(domain, (__bridge CFStringRef)(label), auth, false, &removeError)' "$launcher") == 2 ]] || exit 1
xcodebuild -project Sparkle.xcodeproj -scheme Sparkle -configuration Release \
  -derivedDataPath "$work/derived" -onlyUsePackageVersionsFromResolvedFile \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO ARCHS=arm64 build >&2
framework="$work/derived/Build/Products/Release/Sparkle.framework"
test -x "$framework/Sparkle"
test -x "$framework/Versions/B/Autoupdate"
test -x "$framework/Versions/B/Updater.app/Contents/MacOS/Updater"
printf '%s\n' "$framework"
