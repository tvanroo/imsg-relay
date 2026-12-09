# iMsg Relay — Operations & Maintenance Quick Reference

For full overview, Quick Start, and AI Agent Gmail Search Cookbook, see [README.md](README.md).
For click-by-click Google Cloud OAuth setup, see [docs/OAUTH_SETUP.md](docs/OAUTH_SETUP.md).
For the portable AI Agent Skill, see [skills/imsg-relay/SKILL.md](skills/imsg-relay/SKILL.md).

## Local Paths on macOS

| Item | Path / Identifier |
|---|---|
| Installed GUI App | `/Applications/iMsg Relay.app` |
| Bundled CLI Binary | `/Applications/iMsg Relay.app/Contents/MacOS/imsg` |
| Config File | `~/.config/imsg-relay/config.json` |
| SQLite State / Dedup DB | `~/Library/Application Support/imsg-relay/state.sqlite` |
| Logs Directory | `~/Library/Logs/imsg-relay/` |
| LaunchAgent Plist | `~/Library/LaunchAgents/com.imsg-relay.agent.plist` |
| OAuth Tokens & Secret | macOS Keychain service `com.imsg-relay.google-oauth` |

## Common Maintenance Commands

```bash
# Check status (auth, relayed count, tracked threads, LaunchAgent)
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay status

# Live end-to-end smoke test (Gmail labels + 2-message threading + People API)
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay smoke-test

# Dry-run 1-way Contacts enrichment preview
"/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay contacts-sync --dry-run

# Build signed DMG release
./scripts/release-dmg.sh

# Pull upstream openclaw/imsg updates & rebuild
git fetch upstream && git merge upstream/main
./scripts/build-app.sh
pkill -x IMsgRelayApp || true
rm -rf "/Applications/iMsg Relay.app" && cp -R "build/iMsg Relay.app" "/Applications/iMsg Relay.app"
open "/Applications/iMsg Relay.app"
```
