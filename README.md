# iMsg Relay

**Give any AI agent with Gmail access unified read access to your iMessage and SMS history — locally, privately, and in a single API.**

`iMsg Relay` is a native Apple Silicon macOS menu-bar app and CLI (built as a clean fork of [`openclaw/imsg`](https://github.com/openclaw/imsg)) that watches your local macOS Messages database (`~/Library/Messages/chat.db`) in read-only mode, resolves names and emails from Apple Contacts, and archives conversations into your Gmail mailbox as natural back-and-forth email threads under a fixed label (default: `iMessage`).

- **Zero third-party servers:** Runs 100% locally on your Mac. Talks directly from your Mac to Google's official Gmail API and People API using your own OAuth client.
- **Zero extra MCP servers or custom bridges needed for AI agents:** Any assistant that already has Gmail access (Claude, ChatGPT, Gemini, OpenClaw, Antigravity, Codex, Zapier, custom agents) can immediately search your emails **and** your text messages in one query.
- **Read-only on Messages:** Never sends iMessages or outbound SMTP emails. Uses Gmail's `users.messages.insert` API directly.

---

## Architecture

```mermaid
flowchart LR
    ChatDB["macOS Messages\nchat.db (Read-Only)"] --> IMsgCore["IMsgCore\n(kqueue + poll)"]
    Contacts["Apple Contacts\nCNContactStore"] --> Core["IMsgRelayCore\nFilter • Batch • MIME • Rollover"]
    IMsgCore --> Core
    Core --> State["Local SQLite\nDedup • Thread Map • Resume"]
    Core --> Gmail["Gmail API\nusers.messages.insert"]
    Core --> People["Google People API\nOptional 1-Way Enrichment"]
    GUI["iMsg Relay.app\nSwiftUI Menu Bar + Settings"] <--> Core
```

---

## Key Features

- **Natural Back-and-Forth Gmail Threading:**
  - Incoming texts from contacts with an email in Apple Contacts use their real email (`From: "Jane Doe" <jane@example.com>`), so Gmail natively links their Contact card and `from:jane@example.com` returns both emails and texts.
  - Phone-only contacts use `"Jane Doe (+15550100200)" <15550100200@imessage.local>`.
  - Outgoing texts (and any handle matching your configured **My Identity** or your Apple Contact card) use `From: "Your Name" <you@domain.com>`.
  - **Same-sender burst batching:** Combines consecutive texts from the same sender within a configurable window (default `60s`) and flushes immediately when the other person replies.
  - **Smart 90-message thread rollover:** Gmail caps threads at 100 messages. At 90 emails (configurable), `iMsg Relay` starts `Subject (Part 2)` with a quoted recap of the previous thread's recent messages so AI agents keep continuity.
- **AI-Agent Metadata Built In:**
  - Every email includes structured headers (`X-IMsg-Chat-ID`, `X-IMsg-Service`, `X-IMsg-GUID`, `X-IMsg-Part`, `X-IMsg-Participants`) and a compact plain-text/HTML footer listing channel, sender handle, and all group chat participants.
- **Smart Filtering & Privacy Controls:**
  - Built-in **2FA / OTP & short-code auto-exclusion** so verification codes never reach Gmail or AI agents.
  - **Denylist or Allowlist** mode for specific senders, phone numbers, or group chats.
  - **Keyword and `/regex/`** exclusion rules.
  - Separate toggles for **images** (with automatic **HEIC → JPEG** conversion for Gmail inline previews), **other attachments**, max attachment size cap (default `15 MB`), **tapbacks**, and **edits/unsends**.
  - Configurable **Skip Inbox** (default: archive immediately under `iMessage`) and **Mark as Read**.
- **Optional Light 1-Way Contact Enrichment (Google People API):**
  - Scoped strictly to handles seen in your iMessage chats.
  - Matches existing Google Contacts by phone **or** email and appends missing values without overwriting or duplicating.
  - Supports **Update existing Google Contacts only (never create new)** to avoid cluttering your phone's address book, plus an optional `<phone>@imessage.local` alias for phone-only contacts.
- **Set-and-Forget Reliability:**
  - **Sleep / Wake catch-up** via macOS workspace notifications.
  - **Crash-loop-safe resumable backfill:** Long backfills interrupted by sleep, reboot, or app updates resume automatically on launch, but halt with a warning if 2+ consecutive crashes occur without progress.
  - **Native macOS Menu Bar + Settings GUI** (`iMsg Relay.app`) with an interactive **Setup Checklist**, **Live Smoke Test** button, and built-in **README & Guide**.

---

## Quick Start (macOS Apple Silicon, macOS 14+)

### 1. Download or Build & Install
- **Download prebuilt `.dmg`:** Grab `iMsg-Relay-*-arm64.dmg` from [GitHub Releases](https://github.com/tvanroo/imsg-relay/releases/latest), open it, and drag **iMsg Relay.app** to **Applications**.
- **Or build from source** *(requires Xcode / Swift 6.1+)*:
```bash
git clone https://github.com/tvanroo/imsg-relay.git
cd imsg-relay
./scripts/build-app.sh
cp -R "build/iMsg Relay.app" "/Applications/iMsg Relay.app"
open "/Applications/iMsg Relay.app"
```
*(If you have an Apple Developer certificate in your keychain, `build-app.sh` signs with it automatically so macOS permissions persist across rebuilds. For distribution, run `./scripts/release-dmg.sh`.)*

### 2. Configure Google Cloud OAuth (~2 minutes)
Follow [docs/OAUTH_SETUP.md](docs/OAUTH_SETUP.md) to create a **Desktop app** OAuth Client ID with **Gmail API** and **Google People API** enabled:
- **Google Workspace:** Set Audience to **Internal** (no verification review; refresh tokens never expire).
- **Personal `@gmail.com`:** Set Audience to **External** and Publishing Status to **Production** (avoids 7-day Testing token expiration).

### 3. Complete the 4-Step In-App Setup Checklist
Click the **iMsg Relay** icon in your macOS menu bar → **Open Settings… → Account**:
1. **Full Disk Access:** Click **Open Settings** → add `/Applications/iMsg Relay.app` → toggle ON → quit & reopen.
2. **Apple Contacts:** Click **Grant Access** so phone numbers resolve to names & emails.
3. **Google Account:** Paste your OAuth Client ID + Client Secret → **Save Secret** (stored in macOS Keychain) → **Sign in with Google**.
4. **Live Smoke Test:** Click **Run Smoke Test** to verify Gmail labels, 2-message threading, and People API end-to-end.

---

## Gmail Search Cookbook for AI Agents

AI agents with Gmail access can query relayed iMessages and SMS using standard Gmail search syntax:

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

### Email Schema for Parsers & Agents
- **Subject:** `iMessage: <Contact or Group Name>` (or `iMessage: <Name> (Part 2)` after rollover)
- **Headers:** `X-IMsg-Chat-ID`, `X-IMsg-Service`, `X-IMsg-GUID`, `X-IMsg-Part`, `X-IMsg-Participants`
- **Body Footer:**
  ```text
  --
  Channel: iMessage
  Sender: Jane Doe (+15550100200)
  Participants: Me: Alex Rivera <alex@example.com> (+15550100100); Jane Doe (+15550100200, jane@example.com)
  Chat ID: +15550100200
  ```

---

## Agent Skill & Harness Integration

This repository ships a portable Agent Skill at [`skills/imsg-relay/SKILL.md`](skills/imsg-relay/SKILL.md), Claude Code plugin manifests (`.claude-plugin/`), and a machine-readable overview at [`llms.txt`](llms.txt) compatible with **Claude Code**, **OpenAI Codex**, **Google Antigravity**, **Cursor**, **Gemini CLI**, and **OpenClaw**.

- **Universal (`skills.sh` — Codex, Claude Code, Cursor, Antigravity, Gemini CLI):**
  ```bash
  npx skills add tvanroo/imsg-relay
  ```
- **Claude Code Marketplace:**
  ```text
  /plugin marketplace add tvanroo/imsg-relay
  /plugin install imsg-relay@imsg-relay
  ```
- **Manual install:** Copy `skills/imsg-relay/` into your harness's skills directory (e.g. `~/.agents/skills/imsg-relay/`, `~/.codex/skills/imsg-relay/`, `~/.claude/skills/imsg-relay/`, or `~/.gemini/config/skills/imsg-relay/`).
- **Cloud Assistants (ChatGPT / ChatGPT Dot, Claude.ai, Gemini web):** Cloud assistants don't read local `SKILL.md` files. Click **Copy Cloud AI Prompt** inside `iMsg Relay → Menu Bar → README & Guide…` (or paste into Custom Instructions / Memory):
  > My iMessage and SMS text messages are archived read-only in my Gmail under the `iMessage` label (plus `iMessage/Group` for group chats and `iMessage/SMS` for SMS). Whenever I ask about my texts, messages, or conversations with someone, search my Gmail using `label:iMessage` or `from:email OR to:email` (phone-only contacts use `<digits>@imessage.local`, and long threads roll over into `Part 2`, `Part 3`, etc. with a quoted recap). Never attempt to reply to `@imessage.local` addresses — they are read-only archives.

Product page: [vanroojen.com/products/imsg-relay.html](https://www.vanroojen.com/products/imsg-relay.html)

---

## CLI Reference

The bundled CLI lives at `/Applications/iMsg Relay.app/Contents/MacOS/imsg`:

```bash
imsg relay auth --client-id YOUR_CLIENT_ID.apps.googleusercontent.com
imsg relay status
imsg relay smoke-test
imsg relay run [--dry-run]
imsg relay backfill --days 30 [--dry-run]
imsg relay contacts-sync [--dry-run]
imsg relay install-agent
imsg relay uninstall-agent
```

All upstream `openclaw/imsg` commands (`chats`, `history`, `watch`, `rpc`, etc.) remain available; see [docs/UPSTREAM_IMSG.md](docs/UPSTREAM_IMSG.md).

---

## Local Files & Security

| Item | Location |
|---|---|
| Config JSON | `~/.config/imsg-relay/config.json` |
| SQLite State / Dedup DB | `~/Library/Application Support/imsg-relay/state.sqlite` |
| Logs | `~/Library/Logs/imsg-relay/` |
| LaunchAgent | `~/Library/LaunchAgents/com.imsg-relay.agent.plist` |
| OAuth Tokens & Client Secret | macOS Keychain (`com.imsg-relay.google-oauth`) |

---

## Credits & License

Built on [`openclaw/imsg`](https://github.com/openclaw/imsg) (`IMsgCore` SQLite reader & watcher). Preserves the upstream [LICENSE](LICENSE).
