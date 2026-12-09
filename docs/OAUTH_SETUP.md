# Google Cloud OAuth Setup Guide (`iMsg Relay`)

`iMsg Relay` runs locally on your Mac and authenticates directly to your own Google Cloud OAuth Desktop client (no third-party relay server ever sees your messages or tokens). Setup takes about 2 minutes.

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
   - **If you use Google Workspace (recommended):** Choose **Internal**. No Google verification is required, no warning screen appears, and refresh tokens persist indefinitely.
   - **If you use a personal `@gmail.com` account:** Choose **External**, add your own email under **Test users**, and then click **Publish App** (move Publishing Status from *Testing* to *In production*).
     > **Why Production?** Google revokes OAuth refresh tokens every **7 days** for External apps left in *Testing* mode. In *In production* mode, you'll click **Advanced → Go to iMsg Relay (unsafe)** once during your personal sign-in, and your refresh token will persist without weekly re-auth.
3. **Data Access (Scopes):**
   `iMsg Relay` requests these scopes during PKCE loopback sign-in:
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

1. Open **iMsg Relay → Settings → Account**.
2. Select **Google Workspace (Internal)** or **Personal Gmail**.
3. Paste your **Client ID** and **Client Secret**, click **Save Secret** (stored in macOS Keychain under `com.imsg-relay.google-oauth`), then click **Sign in with Google**.
4. Approve the browser OAuth prompt. The local loopback listener (`127.0.0.1:<ephemeral-port>`) receives the code automatically.
5. Click **Run Smoke Test** in **Settings → Account** to confirm Gmail labels, 2-message threading, and People API access all pass.

---

## Troubleshooting

- **`Error 403: SERVICE_DISABLED`:** Click the **Enable API in Google Cloud** button in the app's error banner (or enable Gmail API + People API in Step 2 above), wait 30 seconds, and retry.
- **`authorization denied (code: 23)`:** Grant **Full Disk Access** to `/Applications/iMsg Relay.app` in **System Settings → Privacy & Security → Full Disk Access**, then quit and reopen the app.
- **No Apple Developer certificate when building from source:** `scripts/build-app.sh` falls back to ad-hoc signing (`-`). Ad-hoc signed builds work, but macOS resets Full Disk Access after each rebuild; re-toggle Full Disk Access after rebuilding, or sign with an Apple Developer certificate (`CODESIGN_IDENTITY="..."`).
