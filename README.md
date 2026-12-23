# imsg CLI & Mac Relay Releases

> **Repository scope:** `tvanroo/imsg-relay` hosts the open-source **`imsg` CLI** (`IMsgCore`, `IMsgHelper`, `IMsgRPC`, and `imsg` — forked from [`openclaw/imsg`](https://github.com/openclaw/imsg)) and the signed, Apple-notarized **Mac Relay** macOS app releases (available on the [Releases tab](https://github.com/tvanroo/imsg-relay/releases/latest) and at [mac-relay.com/download](https://mac-relay.com/download/)).
>
> Proprietary **Mac Relay** application, Cloud Bridge, and website source code live in a private repository.

## Open-Source `imsg` CLI

Build, test, and run the Swift CLI directly from this repository (macOS 14+, Swift 6.1+; read-only core also builds on Linux):

```bash
make lint
make test
make build
```

See [docs/UPSTREAM_IMSG.md](docs/UPSTREAM_IMSG.md) and the CLI docs under [`docs/`](docs/index.md) for `chats`, `history`, `watch`, `send`, `stats`, `rpc`, and Linux usage.

---

## Mac Relay (macOS App Releases)

**Your local macOS hub for unlocking Apple data — bridge conversations in Messages to Gmail for unified AI agent access and archive Apple Photos, Voice Memos, Notes, and Contacts to Immich, NAS, S3, or Restic.**

**Connecting an AI assistant?** Choose by where its MCP connector runs. Claude Desktop can use free Local MCP directly on your Mac. Claude Web uses [Cloud Bridge](https://mac-relay.com/cloud), the cloud MCP server for assistants running outside your Mac, even when you open Claude Web on that same Mac. [Compare connections and permissions](docs/CONNECTIONS.md).

**Setting up Gemini?** [Follow the screenshots](https://mac-relay.com/gemini-gmail#connect). Mac Relay suggests a name when it recognizes the request. Check it before approving. To rename a connection later, select it under **AI Assistants** and choose **Rename**. Flows and assistant messages use that name.

`Mac Relay` (`com.mac-relay.app`) expands `iMsg Relay` (fork of [`openclaw/imsg`](https://github.com/openclaw/imsg)) into a fault-isolated multi-source / multi-destination local macOS archive & relay hub:

1. **Messages → Gmail:** Watches `~/Library/Messages/chat.db` read-only, resolves contacts, batches same-sender bursts, rolls over long threads cleanly under Gmail's 100-message cap, and inserts read-only email threads under a fixed label (default: `iMessage`) so any AI assistant with Gmail access searches emails and texts in a single API call.
2. **Apple Photos → Immich (Direct API) or SMB/NFS & Backups:**
   - **Direct Immich REST API Primary Destination:** Skips SMB/NFS mounting completely on macOS with pluggable LAN / Bonjour / Tailscale service discovery, smart `http`/`https` & custom-port endpoint probing (`:2283`, `:3001`, `:8443`, reverse proxies), sticky URL failover, Keychain API key storage, SHA-1 bulk deduplication, Live Photo pairing (`livePhotoVideoId`), RAW+JPEG & edit Stacks, Albums, Tags, **Apple Photos People/Faces → Immich IoU matching**, and opt-in non-destructive two-way sync (import new Immich uploads, Favorites, Albums, Dates/GPS).
   - **Immutable Filesystem Archive:** Bit-exact originals (HEIC, Video, Live Photo `.heic`+`.mov`, RAW+JPEG), rendered edits + `.aae` adjustments, backdated creation dates, GPS coordinates, captions, titles, keywords, and MWG-RS face regions (via read-only `Photos.sqlite` enrichment) into `YYYY/MM/YYYY-MM-DD_<assetID>/rev-NNNN_<hash>/` folders with Adobe/IPTC `.xmp` sidecars and canonical SHA-256 `manifest.json` files.
3. **Independent Secondary Destinations:** Fan out independently to UUID-verified local/external APFS volumes, S3 / Backblaze B2 / Cloudflare R2 / MinIO (native AWS SigV4 with Keychain secrets), or Restic repositories (env-injected passphrase).
4. **Additional Apple Sources:** Read-only immutable archival for **Voice Memos**, **Apple Notes** (Markdown + metadata), and **Apple Contacts** (`.vcf` + `.json`).

- **Fault Isolation:** Each pipeline runs in its own supervised actor + dedicated SQLite state DB. A disconnected SMB mount, full staging volume, or Photos TCC denial never interrupts `Messages → Gmail`.
- **Non-Destructive Guarantee:** Source deletions never delete archived revisions (`source_deleted_retained`), destination conflicts never overwrite (`conflict`), and cloud-only missing originals stay `pending` (never falsely reported as backed up).
- **100% Backwards-Compatible CLI & Live Upgrade:** Existing `imsg relay ...` commands, `~/.config/imsg-relay/config.json`, `~/Library/Application Support/imsg-relay/state.sqlite`, and Keychain `com.imsg-relay.google-oauth` credentials carry over seamlessly on first launch.

*(For reusable executive summary, value statements, and full technical specification blocks for websites, app listings, and help docs, see [docs/PRODUCT_OVERVIEW.md](docs/PRODUCT_OVERVIEW.md).)*

---

## Architecture

```mermaid
flowchart LR
    subgraph Sources["Read-Only Local Sources"]
        ChatDB["Messages\nchat.db"]
        PhotosLib["Apple Photos\nPhotoKit + Photos.sqlite (RO)"]
        NotesVM["Voice Memos • Notes • Contacts"]
    end

    Supervisor["PipelineSupervisor (Fault-Isolated Actors)\nStaging Quota Guard • SQLite WAL PublicationJournal"]
    ChatDB --> Supervisor
    PhotosLib --> Supervisor
    NotesVM --> Supervisor

    Supervisor --> Gmail["Gmail API + People API\nNatural Threading & Enrichment"]
    Supervisor --> Immich["Immich Direct API\nLAN/Tailscale Failover • Live • Faces"]
    Supervisor --> SMB["Primary SMB / NFS / NAS Archive\nAtomic Rename • XMP • manifest.json"]
    Supervisor --> Secondary["Independent Copy\nAPFS UUID • S3/B2 SigV4 • Restic"]
    NASMarker[".mac-relay-backup-status.json\nOff-NAS Replication Monitor"] -.-> Supervisor
```

---

## Quick Start (macOS Apple Silicon, macOS 14+)

### 1. Download & Install
- **Download prebuilt `.dmg`:** Grab `Mac-Relay-*-arm64.dmg` from [GitHub Releases](https://github.com/tvanroo/imsg-relay/releases/latest) or [mac-relay.com/download](https://mac-relay.com/download/), open it, and drag **Mac Relay.app** to **Applications**.
- Prebuilt releases are Developer ID–signed, Apple-notarized, and stapled. (The `imsg` CLI is built from source in this repository; the proprietary Mac Relay app source lives in a private repository.)

### 2. Connect one or more Google accounts
For an additional personal Gmail inbox, choose IMAP and use a Google app password with two-step verification. Contacts access is optional and uses separate Google authorization.

For Gmail API delivery, follow [docs/OAUTH_SETUP.md](docs/OAUTH_SETUP.md) to create a **Desktop app** OAuth Client ID with **Gmail API** and **Google People API** enabled:
- **Google Workspace:** Choose **Internal** only for accounts in your organization.
- **Personal `@gmail.com`:** Audience = **External**, Publishing Status = **Production** (avoids 7-day Testing expiry).

Open **Connections** to manage sources, storage, Google accounts, local assistants and cloud authorizations. **Flows** shows copies and on-demand access. For your original inbox, select **Messages → Google accounts → Primary**. For additional inboxes choose **Add connection → Google account → Add account**. Messages follows selected conversations across iMessage, SMS and RCS. Older inboxes keep any service restrictions until you choose **Include all texts**. Contact enrichment remains separate. New inboxes start with **All Messages**. Use **Advanced conversation filters** to exclude chats or choose **Only selected chats**. For a small first test, select only your own chat, with contacts and attachments off. Sign in, review the address and selections, then choose **Enable**. Editing preserves the account’s current on or off setting. Select **Voicemail** to send new voicemail transcripts to a separate label. See [how to add and test an inbox](docs/OAUTH_SETUP.md#add-another-inbox).

### 3. Check each source and connection

Choose **Overview → Recheck access** for a passive check. Request Photos, Contacts or local network access only when you need it. If Messages is unavailable, review Full Disk Access for Mac Relay in System Settings and reopen the app. A readable Messages database does not establish access to other sources.

Open **Connections** to choose a source and check setup. An item must be available on the Mac. A local assistant uses free Local MCP. A remote assistant needs Cloud Bridge and its own grant. A Gmail copy remains separate. Review the selected account and its filters before enabling any copy.

**Flows** shows saved copies and assistant reads separately. A block at either end stops that direction. Review both connections if a block remains. Manually paused photo backups stay paused until you choose **Resume backup**. See the [source and access guide](docs/CONNECTIONS.md) for the expanded catalog and compatibility limits.

### 4. Direct Immich API & Silent NFS/SMB Multi-Endpoint Failover

In **Connections**, open the Immich server and choose **Use as assistant library** to select the library for assistant reads. Review **Assistant permissions** before connecting a local or cloud assistant. Changing the primary photo archive leaves the assistant library unchanged. Use **Flows → Edit archive flows** to choose where backups go.

- **Option A — Immich Server (Direct API, recommended for Immich users):** Skip SMB/NFS mounts on your MacBook. Click **Discover Services** (or **Scan Network** inside the Immich editor) to auto-detect responsive Immich servers across your LAN, Bonjour, and Tailscale peers, or enter any IP, custom `host:port` (e.g., `:3001`, `:8443`), or full URL and click **Check & Add** to resolve `http`/`https` & ports automatically (without silent HTTPS downgrade, plus optional per-destination self-signed TLS support). Your Immich API key is stored in Keychain (`com.mac-relay.destinations`) and supports SHA-1 deduplication, native Live Photos, Stacks, Albums, Tags, Apple `Photos.sqlite` People/Faces IoU matching, MWG-RS XMP sidecars, and opt-in non-destructive two-way sync.
- **Option B — Silent NFS / SMB Auto-Mount & Multi-Endpoint Failover:** In **Connections → Add connection → Add storage** (or via `--endpoint` / `--subpath` in CLI), list ordered `nfs://` or `smb://` share endpoints (e.g., `nfs://192.0.2.10/export/shared` + `nfs://100.64.0.10/export/shared`) along with an optional archive subfolder (e.g., `mac-relay-archive`):
  - **Zero manual mounting:** Uses macOS `NetFS` (`NoUI`) under `~/Library/Caches/mac-relay/mounts/` or reuses a matching OS/`autofs` mount if already active.
  - **Sticky & fail-closed:** Stays on the active healthy endpoint (never flapping for performance), fails over silently when unreachable or disconnected mid-copy (`ESTALE` / `EIO`), and refuses to write locally if all endpoints are unreachable.
  - **NFSv3 `resvport` tip:** If your NFS server exports with `sec=sys` requiring privileged source ports on macOS `NetFS`, add `nfs.client.mount.options = vers=3,tcp,resvport` to `/etc/nfs.conf`.

---

## Apple Photos 3-Pass Rollout & Off-NAS Verification

`Mac Relay` is designed around a strict 3-pass validation flow before running a full-library backfill:

1. **Pass 1 — Pilot (`imsg relay photos pilot` & `verify`):**
   Export a small album containing HEIC, video, Live Photo (`.heic`+`.mov`), RAW+JPEG, an edited asset (+`.aae`), a backdated import, and a location/caption edit. Verify files and `.xmp` / `manifest.json` from a machine signed out of Apple; run twice to prove **0 duplicate revisions**.
2. **Pass 2 — Failure Recovery:**
   Atomic `.tmp.<intentID>` upload + `fsync` + read-back SHA-256 verification before atomic `rename` & `latest.json`; `statfs` network-mount guard blocking writes into unmounted `/Volumes/<share>` stubs; SQLite `PublicationJournal` recovery across pre- and post-publish crashes; staging disk floor guard (`ENOSPC`); cloud-only missing original classification (`pending: cloud_original_missing`); non-overwriting conflicts; and `source_deleted_retained` archive retention.
3. **Pass 3 — Baseline Inventory, Bounded Backfill, Reconciliation & Dual Restore:**
   Capture baseline inventory, backfill in bounded batches, and reconcile every asset exhaustively into `verified`, `pending`, `excluded`, `conflict`, or `source_deleted_retained` with `oldestPendingItem`, `missingComponents`, `lastVerifiedDeliveryAt`, and `lastOffNASBackup` reporting.
   Off-NAS replication status is reported via `.mac-relay-backup-status.json`, and `imsg relay photos restore-verify` verifies both a NAS snapshot and an independent copy.

---

## Gmail Search Cookbook for AI Agents

AI agents with Gmail access can query relayed conversations using standard Gmail search syntax:

| Goal | Gmail Search Query |
|---|---|
| All relayed texts | `label:iMessage` |
| Group text threads only | `label:iMessage/Group` |
| SMS / green-bubble texts only | `label:iMessage/SMS` |
| Emails **and** texts with a contact | `from:jane@example.com OR to:jane@example.com` |
| Only texts with a contact | `label:iMessage (jane@example.com OR "Jane Doe")` |
| Texts with a phone-only contact | `label:iMessage 15550100200@imessage.local` |
| Recent texts about a topic | `label:iMessage "car repair" newer_than:14d` |
| Continuation parts of a long thread | `label:iMessage subject:"iMessage: Jane Doe"` |

---

## Documentation & Discovery

A machine-readable overview is available at [`llms.txt`](llms.txt).

Product page: [mac-relay.com](https://mac-relay.com/) · Downloads: [mac-relay.com/download](https://mac-relay.com/download/)

---

## CLI Reference

The bundled CLI lives at `/Applications/Mac Relay.app/Contents/MacOS/imsg`:

```bash
# Messages -> Gmail (unchanged)
imsg relay auth --client-id YOUR_CLIENT_ID.apps.googleusercontent.com
imsg relay status
imsg relay smoke-test
imsg relay run [--dry-run]
imsg relay backfill --days 30 [--dry-run]
imsg relay contacts-sync [--dry-run]
imsg relay install-agent
imsg relay uninstall-agent

# Apple Photos -> Immich Direct API (or SMB/NFS / Local Volume)
IMMICH_API_KEY="your-key" imsg relay photos pilot --album "Pilot" \
  --immich-url "http://192.0.2.10:2283,https://100.64.0.10:2283"
imsg relay photos two-way-sync --dest-id <immich-dest-id>
imsg relay photos pilot --album "Pilot" --dest /Volumes/PhotosArchive --require-network-mount
imsg relay photos pilot --album "Pilot" \
  --endpoint nfs://192.0.2.10/export/shared \
  --endpoint nfs://100.64.0.10/export/shared \
  --subpath mac-relay-archive
imsg relay photos verify --dest-id <id> [--dest /Volumes/PhotosArchive]
imsg relay photos status [--dest-id <id>] [--dest /Volumes/PhotosArchive]
imsg relay photos backfill --batch-size 50 [--dest-id <id> | --dest /Volumes/PhotosArchive]
imsg relay photos reconcile [--dest-id <id> | --dest /Volumes/PhotosArchive]
imsg relay photos restore-verify --snapshot /Volumes/PhotosArchive --independent-copy /Volumes/BackupDrive/Photos --sample 5

# Additional Apple Sources (Voice Memos, Apple Notes, Contacts Snapshot)
imsg relay sources run --dest /Volumes/AppleBackups
imsg relay sources status
```

All upstream `openclaw/imsg` commands (`chats`, `history`, `watch`, `rpc`, etc.) remain available; see [docs/UPSTREAM_IMSG.md](docs/UPSTREAM_IMSG.md).

---

## Start Mac Relay automatically

Move Mac Relay to Applications and open it once. New installations start automatically when you sign in after a restart. If macOS asks for approval, open **System Settings → General → Login Items & Extensions** and allow Mac Relay.

To change this, open **Overview → Mac permissions → Launch Mac Relay at login**. Mac Relay replaces an enabled iMsg Relay app login item after macOS confirms registration. Disabled login items and custom or command-line jobs stay unchanged.

## Local Files & Security

| Item | Location |
|---|---|
| Multi-Relay Config JSON | `~/.config/mac-relay/config.json` |
| Legacy Messages Config JSON | `~/.config/imsg-relay/config.json` |
| Messages Dedup / State DB | `~/Library/Application Support/imsg-relay/state.sqlite` |
| Photos Inventory DB | `~/Library/Application Support/mac-relay/photos-state.sqlite` |
| Two-Phase Publication Journal | `~/Library/Application Support/mac-relay/journal.sqlite` |
| Staging Directory | `~/Library/Caches/mac-relay/staging/` |
| Managed NFS/SMB Mounts | `~/Library/Caches/mac-relay/mounts/` |
| Logs | `~/Library/Logs/mac-relay/` |
| CLI or legacy LaunchAgent | `~/Library/LaunchAgents/com.mac-relay.agent.plist` |
| OAuth Keychain | macOS Keychain (`com.imsg-relay.google-oauth`) |
| Destination Secrets Keychain | macOS Keychain (`com.mac-relay.destinations`) |

---

## Credits & License

Built on [`openclaw/imsg`](https://github.com/openclaw/imsg) (`IMsgCore` SQLite reader & watcher). Preserves the upstream [LICENSE](LICENSE).
