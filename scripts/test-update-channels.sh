#!/bin/bash
# Stop at the missing artifact guard. No signing identity, network or key access.
set -euo pipefail
cd "$(dirname "$0")/.."
function assert_feed_guard() {
  local expected=$1 output
  shift
  if output=$(scripts/generate-appcast.sh --dmg /dev/null/missing.dmg "$@" 2>&1); then
    echo "Unexpected appcast generation" >&2
    exit 1
  fi
  [[ "$output" == *"$expected"* ]] || { echo "$output" >&2; exit 1; }
}
assert_feed_guard 'DMG not found' --env prod --version 2.0.0
assert_feed_guard 'stable requires' --env prod --version 2.0.0-dev.1
assert_feed_guard 'invalid release channel' --channel typo
assert_feed_guard 'installed app signing key' --env staging --channel development --version 2.0.0-dev.1
assert_feed_guard 'expected X.Y.Z-dev.N' --env prod --channel development --version 2.0.0
assert_feed_guard 'wrong development feed' --env prod --channel development --version 2.0.0-dev.1 --out appcast.xml
assert_feed_guard 'DMG not found' --env prod --channel development --version 2.0.0-dev.1 --out appcast-development.xml
echo "7 channel guards passed"
