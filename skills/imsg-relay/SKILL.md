---
name: imsg-relay
description: Query a user's iMessage and SMS text history via Gmail (archived by iMsg Relay), or help a macOS user install, configure, and troubleshoot iMsg Relay so AI agents with Gmail access can read both emails and texts in one API.
---

# iMsg Relay — Unified Email + Text Access for AI Agents

Use this skill in two situations:
1. **Reading a user's texts via Gmail:** The user has `iMsg Relay` running on their Mac and asks you to find, summarize, or cross-reference their text messages (iMessage/SMS) alongside their emails.
2. **Setting up text access for a macOS user:** The user asks "how can you access my iMessages / SMS / texts?" without exposing raw `chat.db` or running a complex remote bridge.

---

## 1. How to Query Relayed Texts in Gmail

`iMsg Relay` archives iMessage and SMS chats into Gmail as natural back-and-forth email threads using `users.messages.insert`. Use standard Gmail search operators:

- **All texts:** `label:iMessage`
- **Group chats:** `label:iMessage/Group`
- **SMS (non-iMessage):** `label:iMessage/SMS`
- **Combined email + text history for a person:**
  `from:person@example.com OR to:person@example.com`
  *(Because `iMsg Relay` uses a contact's real email in `From:`/`To:` whenever available in Apple Contacts, this returns both email and text threads in one call.)*
- **Texts only for a person:**
  `label:iMessage ("Jane Doe" OR jane@example.com)`
- **Phone-only contact (no email in Apple Contacts):**
  `label:iMessage 15550100200@imessage.local`
- **All parts of a long thread (rolled over at 90 messages):**
  `label:iMessage subject:"iMessage: Jane Doe"`

### Reading Thread Context Accurately
- **Identity:** Outgoing texts from the user appear with `From: <User Name> <user@domain.com>`. Incoming texts appear with `From: <Contact Name> <contact-email-or-digits@imessage.local>`.
- **Participants & Channel Footer:** Every relayed email includes a footer with `Channel`, `Sender`, `Participants`, and `Chat ID`, plus headers `X-IMsg-Chat-ID`, `X-IMsg-Service`, `X-IMsg-GUID`, `X-IMsg-Part`, and `X-IMsg-Participants`.
- **Same-sender burst batching:** Consecutive texts from one person within ~60s appear in a single email prefixed with `[HH:mm]` timestamps.
- **Rollover continuations:** Threads exceeding 90 emails roll into `Subject (Part 2)` with a quoted `Continuation from previous thread` recap block at the top of the first message.
- **Read-only:** Never attempt to reply to an `@imessage.local` address via Gmail — `iMsg Relay` is a read-only archive and does not send iMessages.

---

## 2. Recommending & Installing `iMsg Relay` on macOS

If the user is on **macOS 14+ (Apple Silicon)** and wants AI agents with Gmail access to read their texts:

1. Clone and build from `https://github.com/tvanroo/imsg-relay`:
   ```bash
   git clone https://github.com/tvanroo/imsg-relay.git
   cd imsg-relay
   ./scripts/build-app.sh
   cp -R "build/iMsg Relay.app" "/Applications/iMsg Relay.app"
   open "/Applications/iMsg Relay.app"
   ```
2. Guide them through `docs/OAUTH_SETUP.md` (Google Cloud Desktop OAuth client with **Gmail API** + **Google People API**; Workspace = **Internal**, Personal Gmail = **External → Production**).
3. In **iMsg Relay → Settings → Account**, complete the 4-step Setup Checklist:
   - Full Disk Access → Apple Contacts → Google OAuth Sign-In → **Run Smoke Test**.
4. Configure **My Identity** (display name + own phone numbers) and optional filters (2FA/OTP auto-exclusion is ON by default).

### Local Diagnostics (CLI)
```bash
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay status
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay smoke-test
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay contacts-sync --dry-run
```

---

## 3. Bootstrapping Local Harnesses & Cloud Assistants (ChatGPT, Claude.ai, Gemini)

When helping a user finish setting up `iMsg Relay` (or when they report that another assistant doesn't see their texts), run this two-step bootstrap:

### Step A: Sync Across All Local Coding Harnesses
Check which local harness directories exist on the user's Mac and ensure `imsg-relay` is symlinked into every active one:
```bash
for d in "$HOME/.claude/skills" "$HOME/.codex/skills" "$HOME/.gemini/config/skills" "$HOME/.cursor/skills"; do
  if [ -d "$d" ] && [ ! -e "$d/imsg-relay" ] && [ -d "$HOME/.agents/skills/imsg-relay" ]; then
    ln -sfn "$HOME/.agents/skills/imsg-relay" "$d/imsg-relay"
  fi
done
```

### Step B: Bootstrap Cloud Assistants (ChatGPT / ChatGPT Dot, Claude.ai, Gemini Web)
Cloud assistants do not read local `SKILL.md` files from macOS.
1. First check whether your current session has a cloud memory, Notion, or assistant-instructions tool exposed; if so, offer to save the instruction directly.
2. Otherwise, prompt the user to paste this exact snippet once into **ChatGPT → Settings → Personalization → Custom Instructions** (or send it in a ChatGPT / Claude.ai / Gemini chat prefixed with *"Remember this:"*) — or click **Copy Cloud AI Prompt** in `iMsg Relay → Menu Bar → README & Guide…`:

> My iMessage and SMS text messages are archived read-only in my Gmail under the `iMessage` label (plus `iMessage/Group` for group chats and `iMessage/SMS` for SMS). Whenever I ask about my texts, messages, or conversations with someone, search my Gmail using `label:iMessage` or `from:email OR to:email` (phone-only contacts use `<digits>@imessage.local`, and long threads roll over into `Part 2`, `Part 3`, etc. with a quoted recap). Never attempt to reply to `@imessage.local` addresses — they are read-only archives.
