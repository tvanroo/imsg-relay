import AdditionalSourcesCore
import Commander
import Foundation
import IMsgCore
import IMsgRPC
import RelayCore

extension RelayCommand {
  static func runSourcesSubcommand(values: ParsedValues, runtime: RuntimeOptions)
    async throws
  {
    let subaction = (values.argument(1) ?? "status").lowercased()
    let multiConfig = try MultiRelayConfigStore().load()
    guard subaction == "status" || subaction == "run" else {
      throw ParsedValuesError.invalidOption(
        "sources subaction '\(subaction)' (expected: run, status)")
    }
    let copies = try sourceCopies(
      values: values, config: multiConfig, status: subaction == "status")
    try SourcesInventoryStore.migrateLegacyIfNeeded(config: multiConfig)
    if subaction == "status" {
      if copies.isEmpty {
        if hasArchiveSetup(multiConfig) {
          StdoutWriter.writeLine("No sources have a saved archive destination.")
          return
        }
        try showSourcesStatus(
          inventory: SourcesInventoryStore(), sources: [.voiceMemos, .notes, .contacts])
      }
      for copy in copies {
        StdoutWriter.writeLine("Destination: \(copy.destination.name)")
        try showSourcesStatus(
          inventory: SourcesInventoryStore(destinationID: copy.destination.id),
          sources: copy.sources)
      }
      return
    }
    let staging = StagingManager()
    for copy in copies {
      let dest = try savedArchive(
        copy.destination, requireNetwork: values.flag("requireNetworkMount"))
      let inv = try SourcesInventoryStore(destinationID: copy.destination.id)
      StdoutWriter.writeLine("Destination: \(copy.destination.name)")
      try await runSources(
        copy.sources, config: multiConfig, dest: dest, inv: inv, staging: staging)
    }
  }

  private static func showSourcesStatus(inventory: SourcesInventoryStore, sources: [ArchiveSource])
    throws
  {
    for (kind, source) in [
      (PipelineKind.voiceMemos, ArchiveSource.voiceMemos), (.appleNotes, .notes),
      (.contactsSnapshot, .contacts),
    ] where sources.contains(source) {
      let items = try inventory.items(sourceKind: kind)
      let verified = items.filter { $0.status == .verified }.count
      let retained = items.filter { $0.status == .sourceDeletedRetained }.count
      StdoutWriter.writeLine(
        "\(kind.displayName): verified=\(verified), retainedDeleted=\(retained)")
    }
  }

  private static func runSources(
    _ sources: [ArchiveSource], config multiConfig: MultiRelayConfig, dest: any ArchiveDestination,
    inv: SourcesInventoryStore, staging: StagingManager
  ) async throws {
    if sources.contains(.voiceMemos) {
      let vmSource = VoiceMemosSource(
        recordingsDirectory: URL(
          fileURLWithPath: multiConfig.additionalSources.voiceMemosSourcePath, isDirectory: true),
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let vmRes = try await vmSource.syncOnce()
      StdoutWriter.writeLine(
        "Voice Memos: scanned=\(vmRes.scanned), created=\(vmRes.revisionsCreated), skipped=\(vmRes.skippedIdentical)"
      )

    }
    if sources.contains(.notes) {
      let notesSource = AppleNotesSource(
        noteStoreDatabasePath: multiConfig.additionalSources.notesDatabasePath,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let notesRes = try await notesSource.syncOnce()
      StdoutWriter.writeLine(
        "Apple Notes: scanned=\(notesRes.scanned), created=\(notesRes.revisionsCreated), skipped=\(notesRes.skippedIdentical)"
      )

    }
    if sources.contains(.contacts) {
      #if os(macOS)
        let contactsProvider = LiveAppleContactsSnapshotProvider()
      #else
        let contactsProvider = InMemoryContactsSnapshotProvider(records: [])
      #endif
      let contactsSource = ContactsSnapshotSource(
        provider: contactsProvider,
        inventoryStore: inv,
        stagingManager: staging,
        destination: dest
      )
      let csRes = try await contactsSource.snapshotNow()
      StdoutWriter.writeLine(
        "Contacts Snapshot: contacts=\(csRes.contactCount), newRevision=\(csRes.createdNewRevision), rev=\(csRes.revisionName)"
      )
    }
  }
}
