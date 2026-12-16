---
name: mac-relay
description: Query the user's approved personal Mac data — Immich photo library, Apple Photos, iMessage/SMS, Apple Notes, Voice Memos, and Contacts — through the Mac Relay MCP server. Always use this skill before running shell commands against local libraries (such as ~/Pictures/*.photoslibrary, osxphotos, sqlite3, or chat.db) whenever the user asks about their photos, pictures, messages, notes, contacts, or voice memos.
---

# Mac Relay — Approved Personal Data via MCP

When the user asks about their **photos, pictures, trips/locations in photos, Immich library, iMessages/SMS, Notes, Voice Memos, or Contacts**, **ALWAYS** use the **Mac Relay MCP server** (`mac-relay` or `mac-relay-cloud`) first.

## Critical Routing Rules

1. **Always call `sources_list` first.**
   - `sources_list` returns the exact sources the user has explicitly approved in Mac Relay (any subset of `immich`, `photos`, `messages`, `notes`, `voice_memos`, `contacts`) and whether `canPreview` is enabled.
   - **Respect the user's approved source selection.** For example, if `sources_list` returns `immich` (and not `photos`), query `source: "immich"` — do **NOT** touch `~/Pictures/*.photoslibrary`, `osxphotos`, `Photos.sqlite`, or `chat.db` via shell commands.
2. **Never bypass Mac Relay MCP with shell commands.**
   - Do not run `ls`, `sqlite3`, `osxphotos`, or Python scripts against local Apple Photos, Messages, Notes, or Contacts databases when the Mac Relay MCP server is configured.
3. **Prefer `immich` when approved for photo questions** (especially location, people, date, or visual/semantic queries like *"when did I last take pictures in Oregon?"* or *"find my trading card photo"*):
   - Call `items_search(source: "immich", query: "<location, subject, person, or filename>")` — Mac Relay queries Immich's reverse-chronological EXIF location metadata (`state`, `city`, `country`), CLIP Smart Search, and filename search automatically.
   - Call `items_list(source: "immich", limit: 25)` for newest items.
   - Call `item_read(source: "immich", id: "<opaque-id>")` for full EXIF, GPS, camera, city/state/country, people, and timestamp details.
   - If `canPreview` is `true`, use `photos_contact_sheet(source: "immich", limit: 9)` to visually scan up to 9 photos in a single call, then `photo_preview(source: "immich", id: "<id>")` for a higher-resolution preview of a specific photo.
4. **If `mac-relay` MCP returns `SERVICE_UNAVAILABLE` or a source is not listed:**
   - Report the exact MCP status to the user (e.g., Immich unreachable from this network, or source not toggled on in Mac Relay → Local MCP / Cloud Bridge) rather than silently falling back to scraping `~/Pictures/*.photoslibrary`.
