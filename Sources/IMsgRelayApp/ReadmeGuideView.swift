import IMsgRelayCore
import RelayCore
import SwiftUI

struct ReadmeGuideView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var copiedPrompt = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        headerSection
        guideSection(
          title: "Use a second Gmail inbox with your assistant",
          body: """
            In Connections, choose Add connection → Google account, then Add account. New accounts start \
            with All Messages. Use Advanced conversation filters to exclude conversations or choose just \
            one. Messages follows conversations across iMessage, SMS and RCS on this Mac. Leave Contacts and \
            attachments off if you only need text.

            Personal Gmail already has IMAP on. Check 2-Step Verification, create an app password in that \
            same account, then choose Check IMAP. Workspace may require administrator approval. You can also \
            use the Gmail API. Contacts needs its own Google sign-in. Review the summary and choose Enable. \
            Look for a new message in that inbox under the iMessage label, then connect that same inbox to \
            your assistant. Calendar access is separate.

            Your primary inbox keeps its settings. Added inboxes start with new messages. When you turn a \
            route back on it catches up under the current filters.
            """
        )
        quickLinksBar
        Divider()

        guideSection(
          title: "1. What Mac Relay Does",
          body: """
            Mac Relay is a local-first Apple Silicon macOS hub that unlocks your Apple data across open \
            destinations — without routing private messages, photos, or credentials through third-party \
            cloud middlemen:

            Open Connections to manage sources, accounts, storage, local assistants and cloud \
            authorizations. Open Flows to see what gets copied or read on demand. Close the window to keep \
            Mac Relay running in the menu bar.

            • Messages → Gmail reads macOS Messages (~/Library/Messages/chat.db) read-only, resolves \
            contacts, batches bursts, rolls over threads safely under Gmail's 100-message cap, filters \
            2FA/OTP noise, and inserts natural email threads so any AI agent with Gmail access searches \
            emails and texts together.
            • Apple Photos -> Immich (Direct API) or SMB/NFS & Backups: Connects directly to Immich over \
            LAN/Tailscale HTTP(S) with smart custom-port probing and sticky failover (SHA-1 deduplication, \
            Live Photos, Stacks, Albums, Tags, Apple Photos People/Faces IoU matching, and opt-in \
            non-destructive 2-way sync), or archives bit-exact originals (HEIC, Video, Live Photo paired \
            .mov, RAW+JPEG), rendered edits + .aae, captions/titles/keywords, GPS, and MWG-RS face regions \
            into immutable YYYY/MM/YYYY-MM-DD_<id>/rev-NNNN_<hash>/ folders with .xmp sidecars and SHA-256 \
            manifest.json.
            • Secondary Independent Destinations: Fan out to UUID-verified external APFS drives, S3 / \
            Backblaze B2 / Cloudflare R2 / MinIO (AWS SigV4 + Keychain creds), or Restic repositories.
            • Additional Apple Sources: Read-only immutable archival for Voice Memos, Apple Notes (Markdown \
            + metadata), and Apple Contacts snapshots (vCard + JSON).
            """
        )

        guideSection(
          title: "2. Where Everything Lives on This Mac",
          body: """
            • App Bundle:        /Applications/Mac Relay.app (Bundle ID: com.mac-relay.app)
            • Bundled CLI:       /Applications/Mac Relay.app/Contents/MacOS/imsg
            • GitHub Repo:       https://github.com/tvanroo/imsg-relay
            • Multi-Relay Config:\(RelayCorePaths.configFile.path)
            • Legacy Msg Config: \(RelayPaths.configFile.path) (preserved seamlessly)
            • Legacy Msg State:  \(RelayPaths.stateDatabase.path) (preserved seamlessly)
            • Photos Inventory:  \(RelayCorePaths.photosDatabase.path)
            • Publish Journal:   \(RelayCorePaths.journalDatabase.path)
            • Managed Mounts:    \(RelayCorePaths.managedMountsDirectory.path)
            • Logs Folder:       \(RelayCorePaths.logsDirectory.path)
            • LaunchAgent Plist: \(RelayCorePaths.launchAgentPlist.path)
            """
        )

        guideSection(
          title: "3. Pass 1 -> Pass 2 -> Pass 3 Photos Acceptance Workflow",
          body: """
            1. Pass 1 (Pilot): Create a small album (HEIC, video, Live Photo, RAW+JPEG, edited photo, \
            backdated import, caption/location edit), run Pilot, verify files & metadata on a machine signed \
            out of Apple, and re-run Pilot to confirm 0 duplicate revisions.
            2. Pass 2 (Fault Isolation & Crash Safety): Uses local staging with free-disk floor guards, \
            SQLite WAL two-phase publication journal (pre- & post-publish crash recovery), statfs \
            network-mount checks (blocks writes to unmounted /Volumes stubs), cloud-only missing original \
            detection (never reported backed up), non-overwriting conflicts, and source-deletion retention.
            3. Pass 3 (Backfill, Reconciliation & Restore): Captures baseline inventory, exports in bounded \
            batches, reconciles every asset into verified / pending / excluded / conflict / \
            source_deleted_retained, monitors NAS off-site backup status (.mac-relay-backup-status.json via \
            scripts/write-offnas-status.sh), and verifies sample restores from snapshots & independent \
            copies.
            """
        )

        guideSection(
          title: "4. Proactive macOS Permissions Bootstrap & Persistent Health Check",
          body: """
            • Request & Verify All Permissions (in Overview): Automatically prompts for Apple Photos \
            (.notDetermined -> system dialog adds Mac Relay.app to System Settings -> Privacy & Security -> \
            Photos) and Apple Contacts without burying prompts behind other windows.
            • Full Disk Access: Required for read-only chat.db, Photos.sqlite (captions/titles/keywords), \
            and NoteStore.sqlite. Use Reveal App + Relaunch App from Overview if macOS asks you to restart \
            after granting FDA.
            • Persistent Health Monitor: Checks permissions and share mounts on app activation and every 30 \
            seconds, automatically resuming paused pipelines as soon as access or network connectivity \
            returns.
            """
        )

        guideSection(
          title: "5. Direct Immich API, Smart Discovery & Silent NFS/SMB Failover",
          body: """
            • Pluggable Service Discovery & Smart Probing: Click Discover Services in Destinations (or Scan \
            Network in the editor) to auto-detect Immich, SMB, NFS, and MinIO servers across LAN, Bonjour, \
            and Tailscale peers. Enter bare IPs, custom host:port values (e.g. :3001, :8443), or \
            reverse-proxy URLs and click Check & Add to resolve HTTP/HTTPS automatically (explicit HTTPS \
            never silently downgrades; self-signed LAN/Tailscale certs can be opted in per destination).
            • Immich Direct API (Recommended Primary): Add ordered LAN + Tailscale server URLs + Keychain \
            API key under Destinations and click Set Photos Primary. Uploads deduplicated originals, links \
            Live Photos, stacks RAW+JPEG/edits, mirrors Albums & Tags, seeds Apple Photos People/Faces via \
            IoU matching, and supports opt-in non-destructive 2-way sync.
            • Ordered NFS/SMB Share Endpoints: Or add primary + fallback URLs (e.g., Home LAN \
            nfs://192.0.2.10/export/shared and Tailscale nfs://100.64.0.10/export/shared) plus an Archive \
            Subpath (e.g., mac-relay-archive). Uses native macOS NetFS (NoUI) or reuses active OS/autofs \
            mounts cleanly without flapping.
            • NFSv3 Reserved Ports Tip: If an NFSv3 server requires resvport, add 'nfs.client.mount.options \
            = vers=3,tcp,resvport' to /etc/nfs.conf once.
            """
        )

        guideSection(
          title: "6. Useful CLI Commands",
          body: """
            Discover network services or smart-probe an Immich host/port:
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay discover --service all [--extended-ports]
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay discover --probe "192.0.2.10:3001"

            Check Messages relay status:
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay status

            Run Photos Pilot (Pass 1) directly into Immich API or failover NFS share:
              IMMICH_API_KEY="..." "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot \
            --album "Pilot" --immich-url "http://192.0.2.10:2283,https://100.64.0.10:2283"
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos two-way-sync --dest-id "<immich-dest-id>"
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot --album "Pilot" --endpoint \
            "nfs://192.0.2.10/export/shared" --endpoint "nfs://100.64.0.10/export/shared" --subpath \
            "mac-relay-archive"
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos verify --dest-id "<dest-id>"

            Run Photos baseline reconciliation & dual restore verification (Pass 3):
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos reconcile --dest-id "<dest-id>"
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos restore-verify --snapshot \
            "/Volumes/PhotosArchive" --independent-copy "/Volumes/BackupDrive/Photos" --sample 5
            """
        )
      }
      .padding(20)
    }
    .frame(minWidth: 660, minHeight: 540)
  }

  private var headerSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Mac Relay — README & Operations Guide")
        .font(.title2.bold())
      Text(
        "Your local macOS hub for unlocking Apple data across Gmail, Immich, NAS, S3, and Restic."
      )
      .foregroundStyle(.secondary)
    }
  }

  private var quickLinksBar: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Label("Connect Cloud AI Assistants (ChatGPT, Claude, etc.)", systemImage: "sparkles")
            .font(.subheadline.weight(.semibold))
          Spacer()
          Button {
            vm.copyCloudAgentPrompt()
            copiedPrompt = true
            Task { @MainActor in
              try? await Task.sleep(nanoseconds: 2_500_000_000)
              copiedPrompt = false
            }
          } label: {
            Label(
              copiedPrompt ? "Copied!" : "Copy Prompt",
              systemImage: copiedPrompt ? "checkmark.circle.fill" : "doc.on.doc"
            )
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }

        Text(
          "If your assistant can search Gmail, use this example for the primary inbox. For another inbox, substitute its Gmail label."
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        Text(vm.cloudAgentBootstrapPrompt)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
      }
      .padding(12)
      .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))

      LazyVGrid(
        columns: [
          GridItem(.flexible(), spacing: 10),
          GridItem(.flexible(), spacing: 10),
        ],
        spacing: 10
      ) {
        quickActionCard(
          icon: "chevron.left.forwardslash.chevron.right",
          title: "Open GitHub Repository",
          subtitle: "tvanroo/imsg-relay docs & releases",
          action: { vm.openGitHubRepo() }
        )
        quickActionCard(
          icon: "slider.horizontal.3",
          title: "Reveal Multi-Relay Config JSON",
          subtitle: "Show config.json in Finder",
          action: { vm.openMultiConfigFile() }
        )
        quickActionCard(
          icon: "cylinder.split.1x2",
          title: "Open State Folder",
          subtitle: "SQLite DBs & publication journal",
          action: { vm.openStateFolder() }
        )
        quickActionCard(
          icon: "doc.text.magnifyingglass",
          title: "Open Logs Folder",
          subtitle: "stdout / stderr logs",
          action: { vm.openLogsFolder() }
        )
      }
    }
  }

  private func quickActionCard(
    icon: String,
    title: String,
    subtitle: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: icon)
          .font(.title3)
          .frame(width: 24)
          .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(subtitle)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer()
        Image(systemName: "arrow.up.forward")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
  }

  private func guideSection(title: String, body: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.headline)
      Text(body)
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
  }
}
