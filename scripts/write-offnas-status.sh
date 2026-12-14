#!/usr/bin/env bash
set -euo pipefail

# Atomically writes `.mac-relay-backup-status.json` into the archive root so
# Mac Relay's OffNASBackupMonitor displays verified off-NAS replication health.
#
# Example (Unraid User Scripts / cron after restic or PBS completes):
#   ./scripts/write-offnas-status.sh \
#     --archive-root /mnt/user/PhotosArchive \
#     --tool restic \
#     --snapshot-id "$(restic snapshots --latest 1 --json | jq -r '.[0].short_id')" \
#     --target "b2:offsite-archive" \
#     --verified true \
#     --bytes 1234567890

ARCHIVE_ROOT=""
TOOL="restic"
SNAPSHOT_ID=""
TARGET=""
VERIFIED="true"
BYTES=""
NOTES=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive-root) ARCHIVE_ROOT="${2:-}"; shift 2 ;;
    --tool) TOOL="${2:-}"; shift 2 ;;
    --snapshot-id) SNAPSHOT_ID="${2:-}"; shift 2 ;;
    --target) TARGET="${2:-}"; shift 2 ;;
    --verified) VERIFIED="${2:-}"; shift 2 ;;
    --bytes) BYTES="${2:-}"; shift 2 ;;
    --notes) NOTES="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --archive-root <dir> --tool <restic|pbs|rclone> --snapshot-id <id> --target <target> [--verified true|false] [--bytes N] [--notes text]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$ARCHIVE_ROOT" || -z "$SNAPSHOT_ID" || -z "$TARGET" ]]; then
  echo "Error: --archive-root, --snapshot-id, and --target are required." >&2
  exit 1
fi

mkdir -p "$ARCHIVE_ROOT"
COMPLETED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
TMP_FILE="${ARCHIVE_ROOT}/.mac-relay-backup-status.json.tmp.$$"
DEST_FILE="${ARCHIVE_ROOT}/.mac-relay-backup-status.json"

VERIFIED_JSON="false"
if [[ "$VERIFIED" == "true" || "$VERIFIED" == "1" ]]; then
  VERIFIED_JSON="true"
fi

BYTES_JSON="null"
if [[ -n "$BYTES" ]]; then
  BYTES_JSON="$BYTES"
fi

python3 - "$COMPLETED_AT" "$TOOL" "$SNAPSHOT_ID" "$TARGET" "$VERIFIED_JSON" "$BYTES_JSON" "$NOTES" "$TMP_FILE" <<'PY'
import json
import sys

completed_at, tool, snapshot_id, target, verified_str, bytes_str, notes, tmp_path = sys.argv[1:9]
payload = {
    "version": 1,
    "completedAt": completed_at,
    "tool": tool,
    "snapshotID": snapshot_id,
    "target": target,
    "verified": verified_str == "true",
    "bytesBackedUp": None if bytes_str == "null" else int(bytes_str),
    "notes": notes if notes else None,
}
with open(tmp_path, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2, sort_keys=True)
    f.write("\n")
PY

mv -f "$TMP_FILE" "$DEST_FILE"
echo "Wrote off-NAS backup status marker: $DEST_FILE (verified=$VERIFIED_JSON, snapshot=$SNAPSHOT_ID)"
