import IMsgRelayCore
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
          title: "1. What iMsg Relay Does",
          body: """
            iMsg Relay runs locally on your Apple Silicon Mac, watches macOS Messages (~/Library/Messages/chat.db) in read-only mode, resolves contact names & emails from Apple Contacts, and inserts each text exchange into your Gmail mailbox using the Gmail API (users.messages.insert).

            • Never sends iMessages or outbound emails.
            • Models incoming & outgoing texts as natural back-and-forth Gmail threads under a fixed label (default: iMessage) so AI agents with Gmail access can search emails and texts in a single API.
            • Batches consecutive texts from the same sender within your configured window and flushes immediately when the other person replies.
            • Automatically rolls over long threads (default: 90 emails, safely under Gmail's 100-message hard limit) into Part 2, Part 3, etc., including a quoted recap of the previous thread for AI continuity.
            """
        )

        guideSection(
          title: "2. Where Everything Lives on This Mac",
          body: """
            • App Bundle:        /Applications/iMsg Relay.app
            • Bundled CLI:       /Applications/iMsg Relay.app/Contents/MacOS/imsg
            • GitHub Repo:       https://github.com/tvanroo/imsg-relay (fork of openclaw/imsg)
            • Config JSON:       \(RelayPaths.configFile.path)
            • State / Dedup DB:  \(RelayPaths.stateDatabase.path)
            • Logs Folder:       \(RelayPaths.logsDirectory.path)
            • LaunchAgent Plist: \(RelayPaths.launchAgentPlist.path)
            • OAuth Keychain:    Service "\(KeychainStore.defaultService)" in macOS Keychain
            """
        )

        guideSection(
          title: "3. Automatic Resume & Crash-Loop Protection",
          body: """
            • Sleep / Wake: On sleep, pending burst batches flush and checkpoints are saved. On wake, the live watcher and Apple Contacts refresh immediately to catch up missed texts.
            • Reboot / App Restart / Updates: Every relayed message GUID and last chat.db ROWID is stored in state.sqlite, so restarts catch up with zero duplicates.
            • Interrupted Backfills: If a long-running backfill is interrupted by sleep, reboot, or an app update/restart, it automatically resumes on next launch (skipping already-relayed GUIDs).
            • Crash-Loop Guard: If a backfill crashes 2+ times consecutively without making forward progress, auto-resume automatically pauses and warns you instead of looping.
            """
        )

        guideSection(
          title: "4. Google Cloud OAuth & Scopes",
          body: """
            • Google Workspace: OAuth Consent Screen = Internal (no app verification; refresh tokens persist indefinitely).
            • Personal Gmail: OAuth Consent Screen = External / Production (avoids 7-day Testing token expiry).
            • Required APIs enabled in Google Cloud Console: Gmail API + Google People API.
            • Scopes: gmail.insert, gmail.labels, gmail.readonly, contacts, userinfo.email.
            • If OAuth ever stops working: open Settings → Account → click Re-authenticate.
            """
        )

        guideSection(
          title: "5. macOS Permissions & Signing",
          body: """
            • Full Disk Access (System Settings → Privacy & Security → Full Disk Access): Required to read ~/Library/Messages/chat.db. If missing, you'll see SQLite error "authorization denied (code: 23)".
            • Contacts (System Settings → Privacy & Security → Contacts): Required to resolve phone numbers to real names & emails. Embedded entitlement: com.apple.security.personal-information.addressbook.
            • Signing: Built & signed via ./scripts/build-app.sh using your Apple Developer ID certificate so macOS TCC permissions stay pinned across rebuilds.
            """
        )

        guideSection(
          title: "6. " + "\"Me\"" + " Identity & Contacts Sync",
          body: """
            • My Identity (Settings → Account): Set your display name and phone number(s) (e.g. +15550100100). Messages/participants matching your handles or your Apple Contact card are attributed to Me <your-email> instead of @imessage.local.
            • Contacts Sync (Settings → Contacts): Optional light 1-way sync from Apple Contacts → Google Contacts for handles seen in iMessage chats.
              - Enable "Update existing Google Contacts only" to enrich existing Gmail contacts without adding new contacts to your phone.
              - "Bridge phone-only contacts" adds <digits>@imessage.local (labeled "iMessage") only to contacts with no real email so Gmail links their contact card.
            """
        )

        guideSection(
          title: "7. Useful CLI & Maintenance Commands",
          body: """
            Check status:
              "/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay status

            Run live end-to-end smoke test (Gmail labels + 2-message threading + People API):
              "/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay smoke-test

            Dry-run Contacts Sync:
              "/Applications/iMsg Relay.app/Contents/MacOS/imsg" relay contacts-sync --dry-run

            Rebuild, sign & reinstall from your local repo clone:
              git fetch upstream && git merge upstream/main
              ./scripts/build-app.sh
              rm -rf "/Applications/iMsg Relay.app" && cp -R "build/iMsg Relay.app" "/Applications/iMsg Relay.app"

            Reset local dedup state (only if you intentionally want to re-backfill from scratch):
              rm ~/Library/Application\\ Support/imsg-relay/state.sqlite*
            """
        )
      }
      .padding(20)
    }
    .frame(minWidth: 640, minHeight: 520)
  }

  private var headerSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("iMsg Relay — README & Operations Guide")
        .font(.title2.bold())
      Text("Local macOS iMessage-to-Gmail archive for unified AI agent access.")
        .foregroundStyle(.secondary)
    }
  }

  private var quickLinksBar: some View {
    VStack(alignment: .leading, spacing: 12) {
      // Cloud AI Assistant Bootstrap Card
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Label("Connect Cloud AI Assistants (ChatGPT, Claude.ai, Gemini)", systemImage: "sparkles")
            .font(.headline)
          Spacer()
          Button {
            vm.copyCloudAgentPrompt()
            copiedPrompt = true
            Task {
              try? await Task.sleep(nanoseconds: 2_500_000_000)
              copiedPrompt = false
            }
          } label: {
            Label(
              copiedPrompt ? "Copied!" : "Copy Prompt",
              systemImage: copiedPrompt ? "checkmark" : "doc.on.doc"
            )
          }
          .buttonStyle(.borderedProminent)
          .fixedSize()
        }
        Text("Cloud assistants don't read local Mac skill files. Paste this prompt once into Custom Instructions or Memory so they know to search your Gmail archive for texts:")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Text(vm.cloudAgentBootstrapPrompt)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

      // 2x2 Quick Actions Grid (never truncates labels; each action explains what it opens)
      LazyVGrid(
        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
        spacing: 10
      ) {
        actionCard(
          title: "GitHub Repository",
          subtitle: "Source code, releases & OAuth docs",
          systemImage: "chevron.left.forwardslash.chevron.right"
        ) { vm.openGitHubRepo() }

        actionCard(
          title: "Reveal Config File",
          subtitle: "Show config.json in Finder",
          systemImage: "gearshape.2"
        ) { vm.openConfigFile() }

        actionCard(
          title: "Open State Folder",
          subtitle: "SQLite dedup & thread map (state.sqlite)",
          systemImage: "cylinder.split.1x2"
        ) { vm.openStateFolder() }

        actionCard(
          title: "Open Logs Folder",
          subtitle: "LaunchAgent stdout/stderr logs",
          systemImage: "doc.text.magnifyingglass"
        ) { vm.openLogsFolder() }
      }
    }
  }

  private func actionCard(
    title: String,
    subtitle: String,
    systemImage: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: systemImage)
          .font(.title3)
          .foregroundStyle(Color.accentColor)
          .frame(width: 24)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer(minLength: 0)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .help("\(title) — \(subtitle)")
  }

  private func guideSection(title: String, body: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.headline)
      Text(body)
        .font(.system(.callout, design: .default))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
  }
}
