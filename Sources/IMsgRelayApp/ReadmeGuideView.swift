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
        quickLinksBar
        Divider()

        guideSection(
          title: "1. What Mac Relay Does",
          body: """
            Mac Relay runs locally on your Apple Silicon Mac as a fault-isolated multi-source / multi-destination archive & relay suite:

            • Messages -> Gmail: Watches macOS Messages (~/Library/Messages/chat.db) read-only, resolves contacts, batches bursts, rolls over threads safely under Gmail's 100-message cap, and inserts read-only email threads under your chosen label.
            • Apple Photos -> SMB/NAS & Backups: Archives bit-exact originals (HEIC, Video, Live Photo paired .mov, RAW+JPEG), rendered edits + .aae adjustments, backdated dates, captions/titles/keywords, and GPS coordinates into immutable YYYY/MM/YYYY-MM-DD_<id>/rev-NNNN_<hash>/ folders with Adobe XMP sidecars and SHA-256 manifests.
            • Secondary Independent Destinations: Fan out to UUID-verified external APFS drives, S3 / Backblaze B2 / R2 (SigV4 + Keychain creds), or Restic repositories.
            • Additional Apple Sources: Voice Memos, Apple Notes (read-only Markdown export), and Apple Contacts snapshots (vCard + JSON).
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
            • Logs Folder:       \(RelayCorePaths.logsDirectory.path)
            • LaunchAgent Plist: \(RelayCorePaths.launchAgentPlist.path)
            """
        )

        guideSection(
          title: "3. Pass 1 -> Pass 2 -> Pass 3 Photos Acceptance Workflow",
          body: """
            1. Pass 1 (Pilot): Create a small album (HEIC, video, Live Photo, RAW+JPEG, edited photo, backdated import, caption/location edit), run Pilot, verify files & metadata on a machine signed out of Apple, and re-run Pilot to confirm 0 duplicate revisions.
            2. Pass 2 (Fault Isolation & Crash Safety): Uses local staging with free-disk floor guards, SQLite WAL two-phase publication journal (pre- & post-publish crash recovery), statfs network-mount checks (blocks writes to unmounted /Volumes stubs), cloud-only missing original detection (never reported backed up), non-overwriting conflicts, and source-deletion retention.
            3. Pass 3 (Backfill, Reconciliation & Restore): Captures baseline inventory, exports in bounded batches, reconciles every asset into verified / pending / excluded / conflict / source_deleted_retained, monitors NAS off-site backup status (.mac-relay-backup-status.json via scripts/write-offnas-status.sh), and verifies sample restores from snapshots & independent copies.
            """
        )

        guideSection(
          title: "4. One-Time macOS Permissions (com.mac-relay.app)",
          body: """
            • Full Disk Access: Required to read Messages (chat.db), Photos.sqlite (captions/titles/keywords), and NoteStore.sqlite read-only.
            • Contacts: Required for sender/recipient resolution, 1-way/2-way enrichment, and Contacts snapshots.
            • Photos: Required for PhotoKit export of bit-exact asset components and live change monitoring.
            """
        )

        guideSection(
          title: "5. Useful CLI Commands",
          body: """
            Check Messages relay status:
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay status

            Run Photos Pilot (Pass 1) & verify idempotency:
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos pilot --album "Pilot" --dest "/Volumes/PhotosArchive" --require-network-mount
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos verify --dest "/Volumes/PhotosArchive"

            Run Photos baseline reconciliation & dual restore verification (Pass 3):
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos reconcile --dest "/Volumes/PhotosArchive"
              "/Applications/Mac Relay.app/Contents/MacOS/imsg" relay photos restore-verify --snapshot "/Volumes/PhotosArchive" --independent-copy "/Volumes/BackupDrive/Photos" --sample 5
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
        "Fault-isolated local macOS archive & relay hub for Messages, Photos, Notes, Voice Memos & Contacts."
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
          "Cloud AI sessions run outside your Mac and cannot see local tools. Paste this instruction into your ChatGPT / Claude / Workspace agent instructions so it finds your relayed texts inside Gmail:"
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
