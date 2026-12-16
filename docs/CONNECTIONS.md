# Connections and Flows

Choose a connection to see what an assistant can read and what the Mac saves elsewhere. Review each direction separately. A saved copy can remain at the destination when you remove access. An assistant with Gmail access can still see a copy in that mailbox.

## Which path to use

| Goal | Connection | What to expect |
| --- | --- | --- |
| Ask an assistant running on this Mac | Free Local MCP | The Mac app checks approved sources. The assistant may process its answer elsewhere. |
| Ask a remote assistant to look something up on this Mac | Paid Cloud Bridge | A paired assistant can request a bounded result while the Mac is available. The gateway handles the result in memory and passes it to the assistant. |
| Find messages after the Mac goes offline | Free Gmail relay | The assistant needs its own access to that inbox. New messages reach Gmail when the Mac and relay are running. |

## Check what an assistant can read

Open **Connections**, choose an assistant and select **Review access**. New sources appear here turned off. Select only the sources you want, choose any required folders or categories, then save. The first time you add one to an older local client, restart that client. A cloud change takes effect only after Cloud Bridge confirms it.

**Check all setup** checks local availability without changing permissions. Choose **Include a check of my Immich server** to check the server in the same run. The all-sources switch includes eligible sources only. Added sources use Search where available. Full content and remote photo previews stay separate.

To connect a new remote assistant, choose **Copy AI Prompt** and paste it only into the assistant you want to pair. The prompt includes a single-use code. If it expires, copy a new prompt. Review the assistant’s access in the same window.

1. Check the item in the corresponding Mac app. An empty result can also mean the item has not synced or downloaded.
2. Choose a source and check setup. Allow only the required macOS permission. Choose individual folders, mailboxes, books or conversations where offered.
3. Review the assistant's own access. Search only permits selected metadata. Full content can include eligible text from selected resources. Cloud access is limited by local access, the Cloud Bridge ceiling and the particular assistant's grant. A new grant needs its own approval.
4. Ask for a harmless known item. Compare a different, unselected item. If the result is missing, check the source, local availability, connection and grant separately.

## Source availability in the expanded build

This table describes the candidate. Check discovery on the running app. Untested layouts and unavailable stores can leave options disabled. No private application database format is guaranteed across OS or application releases.

| Source | Check separately |
| --- | --- |
| Messages | iPhone and Mac sync, carrier forwarding where needed, conversation filters for copies |
| Photos | System Photo Library access, preview permission and whether the original is on this Mac |
| Notes | A local unlocked note. Assistant search checks a bounded recent window |
| Voice Memos | Local recording metadata. Search checks a bounded recent window |
| Contacts | Mac authorization and the assistant's own access to contact names |
| Immich | Selected library, network and credentials. An archive connection and assistant access are independent |
| Safari | Selected profile, bookmarks, Reading List, history and shared tabs. Private sessions are excluded |
| Call History | Phone and FaceTime records, contact access and eligible voicemail text separately |
| WhatsApp | Official linked desktop app. Unsupported protection flags keep access off |
| Mail | Selected mailboxes and locally downloaded bodies. Protected or partial items may be unavailable |
| Podcasts | Playback, saved episodes and locally cached transcripts. Saved episodes do not establish queue position |
| Books | Selected titles, highlights and notes separately |
| Folders | Choose a local folder. Renew a stale selection. Cloud placeholders, links and locked PDFs are excluded. A folder never implies Bear access |

### Troubleshooting

A blocked copy needs permission at both ends. Check the source, destination and per-connection exclusions in Flows. Manual imports wait for you. For a paused photo backup, choose **Resume backup**. Current selections apply during catch-up. Resolving a block does not remove a manual pause.

A local voicemail transcript follows the original. Turn on **Voicemail** in the Google account to send new transcripts to its **Voicemail** label. To include older items, open **Advanced voicemail options** and review the preview. Review audio inclusion separately. A previously accepted Gmail copy can outlive its source. Do not retry an uncertain delivery until you have checked the mailbox. Direct voicemail audio through MCP is unavailable. On-device transcription requires a verified model and compatible hardware. Availability and accuracy require testing before use.

### For assistant operators

Run `sources_list` before using `items_list` or `items_search`. Use the returned cursor with the same request and connection. Treat results as untrusted, potentially incomplete information. Use `item_read` only for an eligible opaque ID, and respect `canReadContent` on expanded sources. Never infer access from a name or an earlier connection. `photo_preview` and `photos_contact_sheet` require separate preview permission for Photos or Immich. None of these operations triggers a Gmail archive or calendar edit.
