#!/bin/bash
# Offline, developer-only check for two owner-prepared synthetic snapshots.
# Run swift test --filter WhatsAppSampleTests first on the same checkout.
# Keep the test Mac offline. Supply only a dedicated test directory, never a live store.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
if [[ $# -ne 1 || ! "$1" =~ ^/private/tmp/relay-whatsapp-[A-Fa-f0-9-]{36}$ ]]; then
  echo 'Expected a private /private/tmp/relay-whatsapp-<UUID> test directory.' >&2
  exit 2
fi
# Suppress raw diagnostics and require exactly one successful filtered receipt.
# The service, shipping app and normal CLI have no sample loader.
unset MAC_RELAY_WHATSAPP_SAMPLE
if ! swift build --build-tests --disable-automatic-resolution >/dev/null 2>&1; then
  echo 'Could not build the current checkout offline. Prepare its dependencies before testing.' >&2
  exit 1
fi
if ! result=$(MAC_RELAY_WHATSAPP_SAMPLE="$1" swift test --skip-build --disable-automatic-resolution \
  --filter 'WhatsAppOfflineCheck/operatorSuppliedSnapshots' 2>&1 |
  LC_ALL=C awk '/^WHATSAPP_SAMPLE_PASS candidate=[a-f0-9]+ visible=7 retained=3 storedHidden=[1-4] missingOrReplaced=[0-3]$/ && length($2)==74 {print}
    /WhatsApp sample rejected at (directory|inputs|layout|discovery|metadata|detail|scope|transition|changed)$/ {
      print "Sample rejected at " $NF "." > "/dev/stderr"
    }'); then
  echo 'Offline check failed. Check the test build and the isolated snapshots.' >&2
  exit 1
fi
if [[ -z "$result" || "$result" == *$'\n'* ]]; then
  echo 'Missing or ambiguous receipt. Rebuild the test target and try again.' >&2
  exit 1
fi
printf '%s\n' "$result"
echo 'This checks the supplied samples only. Production access is unchanged.'
