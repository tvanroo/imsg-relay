# Connect Google accounts in Mac Relay

`iMsg Relay` runs locally on your Mac and authenticates directly to your own Google Cloud OAuth Desktop client (no third-party relay server ever sees your messages or tokens).

---

## Step 1: Create or Select a Google Cloud Project

1. Open [Google Cloud Console](https://console.cloud.google.com/) signed into the Google account where you want iMessages archived.
2. In the top project selector, click **New Project** (e.g., `imsg-relay`) and select it.

## Step 2: Enable Required APIs

Open **APIs & Services → Library** and enable both APIs:
1. **[Gmail API](https://console.cloud.google.com/apis/library/gmail.googleapis.com)** → click **Enable**
2. **[Google People API](https://console.cloud.google.com/apis/library/people.googleapis.com)** → click **Enable**

*(Wait ~30 seconds after enabling for Google's API gateway to propagate.)*

## Step 3: Configure Google Auth Platform (OAuth Consent Screen)

In the left menu, open **Google Auth Platform** (previously called *OAuth consent screen*):

1. **Branding:**
   - App name: `iMsg Relay`
   - User support email & Developer contact email: your email address
   - Save.
2. **Audience:**
   - Choose **Internal** for an organization-only client. A personal Gmail account needs a separate **External** client unless your existing client already supports external accounts.
   - For **External** in testing, add the intended Google account as a test user. You may need to reconnect periodically. Check the app name, publisher and requested permissions before accepting.

3. **Data Access (Scopes):**
   `iMsg Relay` requests these scopes for primary account sign-in:
   - `https://www.googleapis.com/auth/gmail.insert` — insert archived text emails with labels & original timestamps
   - `https://www.googleapis.com/auth/gmail.labels` — resolve/create `iMessage` labels
   - `https://www.googleapis.com/auth/gmail.readonly` — verify account profile and labels
   - `https://www.googleapis.com/auth/contacts` — optional light 1-way contact enrichment via People API
   - `https://www.googleapis.com/auth/userinfo.email` — detect your signed-in Gmail address

## Step 4: Create a Desktop OAuth Client

1. Open **Google Auth Platform → Clients** (or **APIs & Services → Credentials → + Create Credentials → OAuth client ID**).
2. Application type: **Desktop app**.
3. Name: `iMsg Relay Mac`.
4. Click **Create**.
5. Copy the **Client ID** (`xxxx.apps.googleusercontent.com`) and **Client Secret**.

## Step 5: Sign In from `iMsg Relay`

1. Open **Connections → Messages → Google accounts → Primary**.
2. Select **Google Workspace (Internal)** or **Personal Gmail**.
3. Paste your **Client ID** and **Client Secret**, click **Save Secret** (stored in macOS Keychain under `com.imsg-relay.google-oauth`), then click **Sign in with Google**.
4. Approve the browser OAuth prompt. The local loopback listener (`127.0.0.1:<ephemeral-port>`) receives the code automatically.
5. The optional primary smoke test inserts two synthetic emails and reads Google Contacts. It is unnecessary for connecting another account.

## Add another inbox

1. Go to **Connections → Add connection → Google account → Add account**. Enter the primary email of the Google account you will choose in the browser. Give it a name like Personal.
2. New inboxes start with **All Messages**. Open **Advanced conversation filters** to exclude chats or choose **Only selected chats**. For an initial test choose your own conversation from the recent chats list. Leave images, files and contact enrichment off. The selection covers the conversation across iMessage, SMS, MMS and RCS as available in Messages on the Mac. Existing service restrictions remain until you choose **Include all texts**. This does not replay previously skipped messages.
3. For personal Gmail, IMAP is already on. Check the full email address for typos and use a [Google app password](https://support.google.com/accounts/answer/185833) from that same account. Select **Check IMAP** to verify sign-in without saving. With Gmail API or contact enrichment, under **Google sign-in**, use the same setup only if the original client accepts this account. Otherwise enter the separate Desktop client details here. Sign in as the exact address you entered. A mismatch stops setup.
4. The account stays off until you click **Enable** and confirm the summary. First activation starts at the newest message already on the Mac. Only later eligible messages are copied. Allow time for batching, then look under the configured Gmail label in this inbox.
5. Connect your assistant to that same inbox and ask it to search for a distinctive phrase in a new test message. Assistant availability varies. Calendar access and actions require separate permissions.

Select **Voicemail** to copy new voicemail transcripts to their own label. The default is **Voicemail**. **Messages label** controls texts separately. You can edit either label without moving previous copies. For older recordings or optional audio review, open **Advanced voicemail options** on the account.

**While an account is off**, it receives no new transfers. Re-enabling catches up on missed messages using the current filters, including any expanded selection. Saving an edit keeps the account on or off as you left it. Removing it stops the route and clears its local sign-in. Copies in Google and local delivery history remain. Adding the mailbox again starts a fresh route. To withdraw the provider grant, use your Google account settings.

Each added account uses separate Keychain entries and a separate delivery database. Gmail API delivery requests Google email identity, Gmail insert and label permissions. IMAP delivery uses an app password for the selected account. Enabling contact enrichment adds contact access and can update people from up to 250 recent chats independently of message filters. Message headers can include locally resolved contact information even with enrichment off. Contact changes back to Apple, manual backfill, smoke tests and the CLI apply to the primary account only. The Overview switch controls all Google routes in the Mac app.

---

## Troubleshooting

- **`Error 403: SERVICE_DISABLED`:** Click the **Enable API in Google Cloud** button in the app's error banner (or enable Gmail API + People API in Step 2 above), wait 30 seconds, and retry.
- **`authorization denied (code: 23)`:** Grant **Full Disk Access** to `/Applications/iMsg Relay.app` in **System Settings → Privacy & Security → Full Disk Access**, then quit and reopen the app.
- **No Apple Developer certificate when building from source:** `scripts/build-app.sh` falls back to ad-hoc signing (`-`). Ad-hoc signed builds work, but macOS resets Full Disk Access after each rebuild; re-toggle Full Disk Access after rebuilding, or sign with an Apple Developer certificate (`CODESIGN_IDENTITY="..."`).

## Check IMAP before saving an additional inbox

1. Choose the account type and enter its full email address. Personal Gmail already has [IMAP enabled](https://support.google.com/mail/answer/7126229). For Workspace, ask the administrator whether both IMAP and app passwords are allowed.
2. In the same Google account, [check or enable 2-Step Verification](https://myaccount.google.com/signinoptions/two-step-verification), then [create an app password](https://myaccount.google.com/apppasswords) for Mac Relay. If Google hides this option, [check account restrictions](https://support.google.com/accounts/answer/185833) or select Google OAuth (Gmail API).
3. Paste the 16 characters into the secure field and choose **Check IMAP**. The check signs in over TLS without saving a password or copying messages. Sign-in alone does not verify mailbox writes.
4. For mail only, leave **Apple Contacts → Google Contacts** off. Contact updates require their own Google authorization. Review your chat selection, save and enable delivery separately. Check a newly received message in the selected chat. An old message is not a test of new delivery.
