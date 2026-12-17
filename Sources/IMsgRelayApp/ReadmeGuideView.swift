import IMsgRelayCore
import RelayCore
import SwiftUI

struct ReadmeGuideView: View {
  @ObservedObject var vm: RelayViewModel
  @State private var selectedInbox: GmailGuidePrompt?
  @State private var copyResult: String?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        headerSection
        guideSection(
          title: "Choose how your assistant reads",
          body: """
            For free Local MCP, open AI Assistants → Local access. Under Local AI clients, choose \
            your assistant, review its access and choose Copy AI Prompt.

            For remote access, open AI Assistants → Cloud Bridge. Review Cloud permissions and \
            Connection permissions, then choose Copy AI Prompt. Paste it into one assistant. \
            For custom connectors, paste Copy MCP URL into the Server URL field. Keep the browser open, \
            review the request on your Mac and finish in the browser. The assistant can save its \
            sign-in securely. Review access under Connected assistants.

            Mac data stays read-only, even with Full content. Assistant messages require a separate \
            one-way flow under Flows → New flow. To let Mac Relay save copies, review \
            Allow reading and Allow writing in Flows → Routes. Gmail copies remain in that inbox when \
            you turn off assistant access here.
            """
        )
        guideSection(
          title: "Use a second Gmail inbox with your assistant",
          body: """
            In Connections, choose Add connection → Google account, then Add account. New accounts start \
            with All Messages. Use Advanced conversation filters to exclude conversations or choose just \
            one. Messages follows conversations across iMessage, SMS and RCS on this Mac. Leave Contacts and \
            attachments off if you only need text.

            Personal Gmail already has IMAP on. Check 2-Step Verification, create an app password in that \
            same account, then choose Check IMAP. Workspace may require administrator approval. \
            Choose Verify IMAP & Save. If you use the Gmail API or sync Contacts, choose Sign in with \
            Google instead. In the accounts list, review the summary and choose Enable.
            Look for a new message in that inbox under your chosen label, then connect that same inbox to \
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
            Open Connections for sources, accounts and storage. In AI Assistants, choose Add role to \
            describe a connection. Assistants see roles when they check an enabled route or inbox. \
            Open Flows to see what gets copied or read on demand. Close the window to keep \
            Mac Relay running in the menu bar.

            • Messages → Gmail saves copies of the conversations you choose. An assistant needs its \
            own access to that Gmail inbox. Check the assistant’s Gmail permissions separately.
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
          title: "4. Check Mac permissions",
          body: """
            In Overview → Mac permissions, choose Prompt Access for Photos or Contacts if needed. \
            Choose Open Settings to review an existing permission. If Messages needs Full Disk Access, \
            use Reveal App to locate Mac Relay and Relaunch App if macOS asks you to restart it.

            Choose Recheck access after a change. In AI Assistants → Local access, expand a source and \
            choose Check Setup. Previously enabled flows can resume after the last block clears. If you \
            paused a flow yourself, resume it in Flows.
            """
        )

        guideSection(
          title: "5. Direct Immich API, Smart Discovery & Silent NFS/SMB Failover",
          body: """
            • Pluggable Service Discovery & Smart Probing: Open Connections → Add connection → Add storage. \
            Choose Discover Services (or Scan \
            Network in the editor) to auto-detect Immich, SMB, NFS, and MinIO servers across LAN, Bonjour, \
            and Tailscale peers. Enter bare IPs, custom host:port values (e.g. :3001, :8443), or \
            reverse-proxy URLs and click Check & Add to resolve HTTP/HTTPS automatically (explicit HTTPS \
            never silently downgrades; self-signed LAN/Tailscale certs can be opted in per destination).
            • Immich Direct API (Recommended Primary): Add ordered LAN + Tailscale server URLs + Keychain \
            API key under Storage and click Set Primary. Uploads deduplicated originals, links \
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
      Text("Mac Relay guide")
        .font(.title2.bold())
      Text(
        "Review assistant access, saved copies and setup on this Mac."
      )
      .foregroundStyle(.secondary)
    }
  }
}

extension ReadmeGuideView {
  private var gmailSearch: some View {
    let choices = GmailGuidePrompt.choices(primary: vm.config, additional: vm.googleDestinations)
    let choice = choices.count == 1 ? choices.first : choices.first { $0 == selectedInbox }
    return VStack(alignment: .leading, spacing: 8) {
      Label("Search saved messages in Gmail", systemImage: "envelope")
        .font(.headline)
      if choices.isEmpty {
        Text("Choose Messages for a Google account in Connections to see its search example.")
      } else {
        Text(
          "Select the same inbox in your assistant. The prompt includes the label only. "
            + "It doesn’t connect an account or grant access."
        ).font(.callout).foregroundStyle(.secondary)
        if choices.count > 1 {
          Picker("Gmail inbox", selection: $selectedInbox) {
            Text("Choose an inbox").tag(nil as GmailGuidePrompt?)
            ForEach(choices) { item in
              Text(verbatim: item.inbox).tag(Optional(item))
            }
          }
        } else if let choice {
          LabeledContent("Gmail inbox", value: choice.inbox)
        }
        if let choice {
          if let prompt = choice.text {
            Text(verbatim: prompt)
              .font(.callout)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .padding(10)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            HStack {
              Button("Copy Gmail search prompt") {
                copyResult =
                  vm.copyGmailSearchPrompt(choice)
                  ? "Copied" : "Couldn’t copy. Check the inbox and try again."
              }
              .buttonStyle(.borderedProminent)
              if let copyResult { Text(copyResult).foregroundStyle(.secondary) }
            }
          } else {
            Text(
              "Check the Messages label in Connections. For a private or unusual label, select it directly in Gmail."
            )
          }
        }
      }
    }
    .onChange(of: choices) { _, current in
      if let selectedInbox, !current.contains(selectedInbox) { self.selectedInbox = nil }
    }
    .onChange(of: choice) { _, _ in copyResult = nil }
    .task(id: copyResult) {
      guard copyResult != nil else { return }
      try? await Task.sleep(for: .seconds(3))
      if !Task.isCancelled { copyResult = nil }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
  }

  private var quickLinksBar: some View {
    VStack(alignment: .leading, spacing: 12) {
      gmailSearch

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
