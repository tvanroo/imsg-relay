#!/usr/bin/env bash
# Verify the actual embedded arm64 code. A dependency or packaging change
# must not put the synchronous bootout wait back on the app's main thread.
set -euo pipefail
framework="${1:?Pass the embedded Sparkle.framework path}"
for binary in "$framework/Sparkle" "$framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer"; do
  if ! xcrun otool -arch arm64 -tvV "$binary" | awk '
    /[[:space:]]bl[[:space:]].*_SMJobRemove$/ {
      calls++
      if (prev !~ /mov[[:space:]]+w3, (#0x0|#0|wzr)$/) bad++
    }
    { prev=$0 }
    END { exit !(calls == 2 && bad == 0) }'; then
    echo "Cannot confirm both nonblocking SMJobRemove calls in $binary" >&2
    exit 1
  fi
done
echo "Verified nonblocking Sparkle launcher in framework and installer."
