# Mac Relay — Standard Application Summary & Technical Overview

Canonical product positioning, value statements, feature matrix, and technical specifications for **Mac Relay (`v2.3.1`)**. Reuse these sections directly across websites, release notes, app listings, README files, help guides, and AI discovery manifests.

---

## Quick-Copy Positioning Blocks

- **One-Line Tagline:**  
  *Your local macOS hub for unlocking Apple data — bridging Messages to Gmail for AI agents and archiving Apple Photos, Voice Memos, Notes, and Contacts to self-hosted, Apple-independent storage.*
- **Short Directory / GitHub Description (~160 chars):**  
  *Native Apple Silicon macOS app & CLI that archives iMessage/SMS into Gmail for AI agents and syncs Apple Photos, Notes, Voice Memos & Contacts to Immich, NAS, S3, or Restic.*
- **Website Hero Paragraph:**  
  *Apple’s ecosystem excels at capture, not openness. **Mac Relay** runs quietly on your Mac as a local, privacy-first bridge—turning your iMessage and SMS history into searchable Gmail threads any AI assistant can read in one API call, while continuously archiving your Apple Photos, Voice Memos, Notes, and Contacts into Immich, NFS/SMB shares, external drives, S3/Backblaze B2, or Restic with cryptographic verification and zero cloud middlemen.*

---

## 1. Executive Summary

Personal and professional context on macOS is fragmented across proprietary local databases: conversations live inside Messages (`chat.db`), visual history lives inside Apple Photos (`Photos.sqlite` + PhotoKit), and working knowledge lives inside Apple Notes, Voice Memos, and Contacts. Because these stores are isolated from third-party APIs and non-Apple operating systems, users face two persistent gaps:

1. **AI Blind Spots:** Modern AI assistants can search email, calendars, and documents, yet remain blind to iMessage and SMS threads where critical decisions, plans, and contacts live.
2. **Ecosystem Lock-In & Fragile Backups:** Exporting an Apple Photos library (with Live Photos, RAW+JPEG pairs, non-destructive edits, captions, keywords, face tags, and backdated timestamps) to self-hosted platforms like Immich or independent 3-2-1 backups is traditionally manual, lossy, or brittle across network disconnects and iCloud-only assets.

**Mac Relay** (`com.mac-relay.app`) solves both problems with a single native Apple Silicon macOS menu-bar application and companion Swift CLI (`imsg`). Built as a fault-isolated, multi-source / multi-destination relay engine, it runs 100% locally on the user’s Mac—never routing credentials or private data through a third-party SaaS—and continuously bridges Apple’s local stores into open, durable, industry-standard destinations.

---

## 2. Core Value Statements

- **Unified Context for AI Agents (Zero Extra Integrations):**  
  Relays iMessage and SMS conversations into Gmail as natural, back-and-forth RFC 2822 email threads mapped to real contact email addresses. Any AI agent or MCP client with Gmail access immediately searches emails and texts together in a single query—with 2FA/OTP noise filtered out automatically and tapback reactions preserved for conversational meaning.
- **True Apple-Independent Ownership (Open Standards, Forever Readable):**  
  Exports Apple Photos and other Apple sources into immutable, human-browsable folders or directly into Immich via its REST API. Every filesystem revision bundles bit-exact originals, rendered edits + `.aae` adjustment data, standard Adobe/IPTC/MWG-RS `.xmp` sidecars, and a canonical SHA-256 `manifest.json`—fully readable on Linux, Windows, or macOS without an Apple account.
- **Built for Self-Hosters & Real-World Networks:**  
  Handles the operational friction of home labs and mobile Macs automatically: one-click **Discover Services** across LAN, Bonjour, and Tailscale peers; smart HTTP/HTTPS and custom-port probing (`:2283`, `:3001`, `:8443`, reverse proxies) without silent HTTPS downgrades; sticky LAN-to-Tailscale failover; and silent `NetFS` auto-mounting for NFS/SMB shares without `sudo` or manual Finder mounts.
- **Non-Destructive, Crash-Safe, Fail-Closed Engineering:**  
  Source deletions never purge archived copies (`source_deleted_retained`). Destination conflicts never overwrite existing revisions (`conflict`). Cloud-only missing originals remain explicitly `pending` rather than being falsely reported as backed up. Every filesystem publish uses atomic two-phase staging, `fsync`, read-back SHA-256 verification, and a SQLite WAL `PublicationJournal` that recovers cleanly across sleep, reboots, and mid-transfer disconnects.
- **Local-first privacy**
  Direct Mac-to-destination architecture. OAuth tokens, Immich API keys, S3 keys, and Restic passphrases live strictly in the macOS Keychain—never in config JSON, CLI flags, or logs. Unauthenticated network probes never transmit API keys. There is no background usage counter. Starting a Cloud Bridge test drive counts toward monthly first and repeat starts.

---

## 3. Capabilities & Supported Stack (`v2.3.1`)

### Supported Sources (Read-Only Local Access)
| Source | What Is Captured | Key Highlights |
|---|---|---|
| **Messages (iMessage & SMS)** | 1:1 and group chats, attachments, tapback reactions (`❤️`, `👍`, etc.) from `chat.db` | Live-over-backfill priority, same-sender burst batching, automatic 90-message thread rollover with quoted recap, HEIC→JPEG conversion, default 2FA/OTP & short-code exclusion, contact resolution & two-way Apple/Google Contacts enrichment. |
| **Apple Photos** | Bit-exact originals (HEIC, JPEG, Video, Live Photo `.heic`+`.mov`, RAW+JPEG), rendered edits + `.aae`, albums, favorites, GPS, backdated timestamps, plus captions, titles, keywords & named face regions via read-only `Photos.sqlite` | Direct Immich REST API sync (SHA-1 bulk dedup, Live Photo pairing, Stacks, Albums, Tags, IoU People/Face matching, opt-in non-destructive 2-way sync) and/or immutable revisioned archive + `.xmp` + `manifest.json`. Includes 3-pass rollout (Pilot, Failure Drills, Bounded Backfill + Reconciliation + Dual Restore Verify). |
| **Voice Memos** | Audio recordings and recording metadata | Immutable deduplicated archival with retention after source deletion. |
| **Apple Notes** | Notes read-only from `NoteStore.sqlite` | Exported as portable Markdown + metadata; edits create new immutable revisions. |
| **Apple Contacts** | Full address book snapshots | Exported as standard `.vcf` (vCard) + `.json`, deduplicated when unchanged. |

### Supported Destinations
- **Gmail + Google People API** *(Messages pipeline)* — Google Workspace (Internal, non-expiring tokens) and Personal Gmail (External/Production) via browser OAuth 2.0 PKCE.
- **Immich Server (Direct REST API)** *(Recommended Primary for Apple Photos)* — Ordered LAN + Tailscale failover endpoints, custom port & reverse-proxy support, optional per-destination self-signed TLS trust, SHA-1 deduplication, Live Photos, Stacks, Albums, Tags, People/Faces IoU mapping, MWG-RS XMP sidecars, and opt-in two-way sync.
- **Network Shares (SMB / NFS)** — Silent `NetFS` auto-mounting (`NoUI`) with sticky multi-endpoint failover, OS/`autofs` mount reuse, and `statfs` guard that refuses writes to unmounted `/Volumes/` stubs.
- **Local / External APFS Volumes** — Volume UUID verification so backups never land on the wrong drive or mount point.
- **S3-Compatible Object Storage (AWS S3, Backblaze B2, Cloudflare R2, MinIO)** — Native Swift AWS SigV4 signing, multipart uploads, read-back verification, and restore.
- **Restic Repositories** — Env-injected Keychain passphrase (never passed via CLI arguments), idempotency checks, and restore support.
- **Off-NAS Replication Monitoring** — Reads `.mac-relay-backup-status.json` markers (companion script `scripts/write-offnas-status.sh` included for Unraid/PBS/Restic/rclone) to surface off-NAS backup freshness alongside local sync metrics.

### Pluggable Network Service Discovery & Smart Probing
- **Extensible Discovery Architecture (`ServiceDiscoveryEngine` + `ServiceDiscoveryProvider`):** Built-in providers discover **Immich**, **SMB**, **NFS**, and **S3 / MinIO** across local RFC1918 subnets, routed host hints, Bonjour/mDNS, and online Tailscale peers—designed so future sources and destinations plug in cleanly by adding a provider.
- **Smart Endpoint Probing (`ImmichEndpointProbe`):** Auto-navigates bare IPs, non-standard ports (`:3001`, `:8080`, `:8443`), `http`/`https` mismatches, reverse-proxy redirects, and self-signed TLS certificates via unauthenticated `/api/server/ping` and `/api/server/version` checks before credentials are ever used.

---

## 4. Technical Architecture & Specifications

| Dimension | Specification |
|---|---|
| **Platform & Distribution** | Native macOS 14+ (Apple Silicon `arm64`), Swift 6.1, SwiftUI (`NavigationSplitView` card-based UI + menu-bar agent). Distributed outside the Mac App Store as a `Developer ID Application`–signed, hardened-runtime, Apple-notarized, stapled `.dmg` (`com.mac-relay.app`) to preserve full read-only access to `chat.db`, `Photos.sqlite`, `NoteStore.sqlite`, and `NetFS`. |
| **Modular SwiftPM Stack** | `RelayCore` (supervisor, staging quota guard, WAL publication journal, atomic destinations, `NetFS` mount manager, pluggable discovery engine), `IMsgCore` & `IMsgRPC` (upstream `openclaw/imsg` Messages core), `IMsgRelayCore` (Messages→Gmail threading, filtering, OAuth, Contacts sync), `PhotosRelayCore` (PhotoKit + dynamic-schema read-only `Photos.sqlite` enricher, MWG-RS XMP sidecars, reconciler, two-way Immich sync), `AdditionalSourcesCore` (Voice Memos, Notes, Contacts), `IMsgRelayApp` (GUI), and `imsg` (CLI). |
| **Concurrency & Fault Isolation** | Supervised Swift `actor` pipelines (`PipelineSupervisor`) with isolated SQLite WAL state databases (`state.sqlite`, `photos-state.sqlite`, `journal.sqlite`). A failing mount, full staging disk (`ENOSPC`), or revoked Photos permission never interrupts sibling pipelines such as `Messages → Gmail`. |
| **Durability & Archive Layout** | Filesystem archives use `YYYY/MM/YYYY-MM-DD_<shortAssetID>/rev-NNNN_<8hex>/` with atomic `.tmp.<intentID>` upload → `fsync` → read-back SHA-256 verification → atomic `rename` → atomic `latest.json`. Deterministic `revisionFingerprint` guarantees zero duplicate revisions across re-runs. |
| **Proactive macOS Permissions, Throttle Controls & Live Overview Cards** | Built-in TCC bootstrapper raises native macOS prompts for `.notDetermined` Photos, Contacts, and Local Network permissions, provides one-click **Reveal App / Relaunch** for Full Disk Access, and surfaces one unified live progress card per configured relay on **Overview** (with Pause/Resume, Run/Stop, Edit, throughput/ETA, and configurable Rate Limits, Battery/Low Power Mode guards, and Quiet Hours scheduling). |
| **Security & Credential Storage** | All secrets stored in macOS Keychain (`com.imsg-relay.google-oauth`, `com.mac-relay.destinations`). Zero credentials in `~/.config/mac-relay/config.json`, CLI arguments, or logs. Unauthenticated discovery probes strictly omit `x-api-key` and never silently downgrade explicit `https://` to `http://`. |
| **CLI & Agent Interfaces** | Full bundled CLI (`/Applications/Mac Relay.app/Contents/MacOS/imsg relay ...`) supporting `run`, `backfill`, `contacts-sync`, `smoke-test`, `photos` (`pilot`, `verify`, `backfill`, `reconcile`, `restore-verify`, `two-way-sync`), `sources`, and `discover` (human + `--json` output), plus portable AI Agent Skill (`skills/imsg-relay/SKILL.md`) and `llms.txt`. |

---

## 5. Short "About Mac Relay" Blurb (for Help Files & App Listings)

> **Mac Relay** is a local-first macOS utility that frees your Apple data without giving up Apple’s apps. It quietly mirrors iMessage and SMS threads into Gmail so your AI assistants can search emails and texts together, and archives your Apple Photos, Voice Memos, Notes, and Contacts to Immich, NAS shares (SMB/NFS), external drives, S3/Backblaze B2, or Restic. With automatic LAN/Tailscale discovery, silent network-share failover, cryptographic verification, and Keychain-only credential storage, Mac Relay keeps your personal archive open, resilient, and completely under your control.
