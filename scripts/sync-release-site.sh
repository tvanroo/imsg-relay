#!/usr/bin/env bash
set -euo pipefail

# The reviewed platform operator is the sole website deployment path.
# Keep the version/build/dmg arguments for existing release tooling.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 -B "$ROOT_DIR/scripts/release_site.py" "$@"
