import AppKit
import RelayReadModel
import SwiftUI

struct FolderChoice: Identifiable {
  let id: String
  let title: String
  let available: Bool

  static func choices(_ bookmarks: [String: Data]) async -> [FolderChoice] {
    await Task.detached(priority: .utility) {
      var choices: [FolderChoice] = []
      let reader = LiveScopedReaders.make()[.folders]
      for (id, bookmark) in bookmarks {
        var stale = false
        let url = try? URL(
          resolvingBookmarkData: bookmark,
          options: [.withSecurityScope, .withoutUI, .withoutMounting],
          relativeTo: nil, bookmarkDataIsStale: &stale)
        let selection = MCPResourceSelection(resourceIDs: [id], bookmarks: [id: bookmark])
        let status = await reader?.status(for: selection)
        choices.append(
          FolderChoice(
            id: id,
            title: url?.path(percentEncoded: false) ?? "Unavailable folder · \(id.prefix(8))",
            available: !stale && status == .authorized))
      }
      return choices.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }.value
  }
}

struct FolderRefreshKey: Equatable {
  let bookmarks: [String: Data]
  let checkedAt: Date?
}

struct FolderAccessView: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @State private var choices: [FolderChoice] = []
  @State private var error: String?
  @State private var pendingRemoval: FolderChoice?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        """
        Choose read-only folders, then select them for each assistant. New eligible files in an approved folder \
        are included. Cloud-only files are skipped.
        """
      )
      .font(.callout)
      ForEach(choices) { folder in
        HStack {
          VStack(alignment: .leading) {
            Text(verbatim: folder.title).lineLimit(3).help(folder.title)
            if !folder.available {
              Text("Choose again and reapprove this folder for each assistant.").foregroundStyle(
                .orange)
            }
          }
          Spacer()
          if !folder.available {
            Button("Choose again…") { choose(replacing: folder.id) }
              .accessibilityLabel("Choose \(folder.title) again")
          }
          Button("Remove…", role: .destructive) { pendingRemoval = folder }
            .accessibilityLabel("Remove \(folder.title)")
        }
      }
      Button("Choose folders…") { choose() }
      if let error { Text(error).foregroundStyle(.orange) }
    }
    .task(
      id: FolderRefreshKey(
        bookmarks: mcpVM.policy.folderBookmarks,
        checkedAt: mcpVM.sourceReadiness[.folders]?.checkedAt)
    ) {
      let result = await FolderChoice.choices(mcpVM.policy.folderBookmarks)
      guard !Task.isCancelled else { return }
      choices = result
    }
    .confirmationDialog(
      "Remove this folder from all assistant selections?",
      isPresented: Binding(
        get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
      presenting: pendingRemoval
    ) { folder in
      Button("Remove folder", role: .destructive) { commit([:], removing: folder.id) }
    } message: { folder in
      Text(
        "Files in \(folder.title) stay on disk. Adding this folder again requires new approvals.")
    }
  }

  private func choose(replacing: String? = nil) {
    do {
      let additions = try Self.chooseFolders(excluding: choices, replacing: replacing)
      guard !additions.isEmpty else { return }
      commit(additions, removing: replacing)
    } catch {
      self.error = Self.choiceError
    }
  }

  static let choiceError =
    "Choose a readable local folder. Avoid hidden or linked folders, app data and folders already listed."

  static func chooseFolders(excluding choices: [FolderChoice], replacing: String? = nil) throws
    -> [String: Data]
  {
    let panel = NSOpenPanel()
    panel.prompt = "Allow read access"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = false
    panel.resolvesAliases = false
    panel.allowsMultipleSelection = replacing == nil
    guard panel.runModal() == .OK else { return [:] }
    var additions: [String: Data] = [:]
    for url in panel.urls {
      let values = try url.resourceValues(forKeys: [
        .isAliasFileKey, .isSymbolicLinkKey, .isHiddenKey, .isPackageKey, .isDirectoryKey,
        .volumeIsLocalKey,
      ])
      guard values.volumeIsLocal == true, url.pathComponents.count > 1,
        url.pathComponents.dropFirst().allSatisfy({
          !$0.hasPrefix(".")
            && $0.caseInsensitiveCompare("9K33E3U3T4.net.shinyfrog.bear") != .orderedSame
        }),
        url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path,
        values.isDirectory == true, values.isAliasFile != true, values.isSymbolicLink != true,
        values.isHidden != true, values.isPackage != true,
        !choices.contains(where: {
          $0.id != replacing && $0.title == url.path(percentEncoded: false)
        }),
        FileManager.default.isReadableFile(atPath: url.path)
      else {
        throw ReaderError.invalid
      }
      additions[UUID().uuidString.lowercased()] = try url.bookmarkData(
        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
        includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    return additions
  }

  private func commit(_ additions: [String: Data], removing: String?) {
    do {
      mcpVM.policy = try mcpVM.policyStore.update { snapshot in
        if let removing { snapshot.folderBookmarks.removeValue(forKey: removing) }
        snapshot.folderBookmarks.merge(additions) { old, _ in old }
      }
      mcpVM.sourceReadiness[.folders] = nil
      error = nil
    } catch {
      self.error =
        "Couldn’t save folder access. Previous selections are unchanged. Retry before leaving."
    }
  }
}
