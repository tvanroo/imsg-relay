# Mac Relay (iMsg Relay v2.0+) — Operations & Maintenance Quick Reference

For full overview, Quick Start, Pass 1–3 Photos rollout, and AI Agent Gmail Search Cookbook, see [README.md](README.md).
For click-by-click Google Cloud OAuth setup, see [docs/OAUTH_SETUP.md](docs/OAUTH_SETUP.md).
For the portable AI Agent Skill, see [skills/imsg-relay/SKILL.md](skills/imsg-relay/SKILL.md).

## Local Paths on macOS

| Item | Path / Identifier |
|---|---|
| Installed GUI App | `/Applications/Mac Relay.app` (`com.mac-relay.app`) |
| Bundled CLI Binary | `/Applications/Mac Relay.app/Contents/MacOS/imsg` |
| Multi-Relay Config File | `~/.config/mac-relay/config.json` |
| Messages Config File (preserved) | `~/.config/imsg-relay/config.json` |
| Messages Dedup DB (preserved) | `~/Library/Application Support/imsg-relay/state.sqlite` |
| Photos Inventory & Journal DBs | `~/Library/Application Support/mac-relay/photos-state.sqlite`, `journal.sqlite` |
| Staging Workspace | `~/Library/Caches/mac-relay/staging/` |
| Managed NFS/SMB Mounts | `~/Library/Caches/mac-relay/mounts/` |
| Logs Directory | `~/Library/Logs/mac-relay/` |
| LaunchAgent Plist | `~/Library/LaunchAgents/com.mac-relay.agent.plist` |
| Keychain Services | `com.imsg-relay.google-oauth`, `com.mac-relay.destinations` |

## Do I need Cloud Bridge?

Use free Local MCP if the assistant runs its connector on your Mac. For a hosted connector such as Claude Web, use Cloud Bridge, Mac Relay’s cloud MCP server. This applies even when Claude Web and Claude Desktop are open side by side. Keep your Mac awake and online, then [choose what each assistant can read](docs/CONNECTIONS.md).

## Cloud Bridge test drives

Local relays and Local MCP are free. [Cloud Bridge](https://mac-relay.com/pricing) costs **$10 USD/year** for up to 3 Macs on a new subscription. Already subscribed? [Manage your account](https://mac-relay.com/manage) to check your renewal details.

Starting the 90-minute test drive uses the same signed request as before. The service counts the first successful start per signing key in a UTC calendar month and counts later starts that month as repeats. The monthly identifier stays out of reporting logs. Opening the app, running it in the menu bar and using local relays send no usage count.

## Common Maintenance Commands

```bash
# Check Messages -> Gmail status (auth, relayed count, tracked threads, LaunchAgent)
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay status

# Live Messages + People API smoke test
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay smoke-test

# Pass 1: Photos Pilot & idempotency verification (Immich Direct API, multi-endpoint NFS/SMB, or mounted path)
IMMICH_API_KEY="your-key" "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot --album "Pilot" \
  --immich-url "http://192.0.2.10:2283,https://100.64.0.10:2283"
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos two-way-sync --dest-id "<immich-dest-id>"
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot --album "Pilot" --dest "/Volumes/PhotosArchive" --require-network-mount
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot --album "Pilot" \
  --endpoint "nfs://192.0.2.10/export/shared" \
  --endpoint "nfs://100.64.0.10/export/shared" \
  --subpath "mac-relay-archive"
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos verify --dest-id "<dest-id>" --dest "/Volumes/PhotosArchive"

# Pass 3: Photos baseline inventory, bounded backfill, reconciliation & restore verification
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos backfill --batch-size 50 --dest "/Volumes/PhotosArchive" --require-network-mount
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos status [--dest-id <id>] [--dest "/Volumes/PhotosArchive"]
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos reconcile --dest "/Volumes/PhotosArchive"
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos restore-verify --snapshot "/Volumes/PhotosArchive" --independent-copy "/Volumes/BackupDrive/Photos" --sample 5

# Smart Immich endpoint probing & network service discovery (LAN, Bonjour, Tailscale)
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay discover --probe "192.0.2.10:3001"
"/Applications/Mac Relay.app/Contents/MacOS/imsg" relay discover --service all [--extended-ports]

# Off-NAS backup marker (run on NAS after Restic/PBS/rclone job completes)
./scripts/write-offnas-status.sh --archive-root /mnt/user/PhotosArchive --tool restic --snapshot-id snap001 --target "b2:bucket" --verified true

# Build signed & Apple-notarized DMG release
VERSION=2.3.1 NOTARY_PROFILE=imsg-notary ./scripts/release-dmg.sh
```
