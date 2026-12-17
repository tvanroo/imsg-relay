import AVFoundation
import CryptoKit
import IMsgRelayCore
import RelayReadModel
import SwiftUI

struct VoicemailGmailSettings: View {
  @ObservedObject var vm: RelayViewModel
  let account: GoogleDestination?
  @ObservedObject private var controller = VoicemailGmailController.shared
  @State private var editingLabel = false
  @State private var labelDraft = ""
  @State private var expanded = false
  @State private var busy = false
  @State private var preview: VoicemailHistoryPreview?
  @State private var lastBatch: VoicemailHistoryPreview?
  @State private var operationIssue: VoicemailReviewAction?
  @State private var confirmRetry: VoicemailRetryConfirmation?
  @State private var session = UUID()
  @StateObject private var player = VoicemailReviewPlayer()

  private var target: VoicemailGmailController.Target {
    .init(account: account, config: account?.config ?? vm.config)
  }

  var body: some View {
    let consent = controller.consent(target)
    VStack(alignment: .leading, spacing: 8) {
      if account == nil {
        Toggle(
          "Voicemail",
          isOn: Binding(
            get: { controller.consent(target) != nil },
            set: { value in
              if value {
                controller.select(target)
                run { current, _ in await controller.refresh(current, vm: vm) }
              } else {
                run { current, _ in await controller.disable(current) }
              }
            }
          )
        ).toggleStyle(.switch)
          .disabled(busy || (consent == nil && target.email.isEmpty))
        if consent != nil {
          LabeledContent("Voicemail label") {
            Text(target.config.voicemailLabel)
            Button("Edit…") {
              labelDraft = vm.config.voicemailLabel
              editingLabel = true
            }.disabled(busy)
          }
        }
      }
      if let consent {
        if let blocker = target.blocker(vm) {
          Label(blocker, systemImage: "pause.circle").foregroundStyle(.secondary)
        } else {
          if let issue = controller.issues[target.key] {
            HStack {
              Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              Button("Check again") {
                run { current, _ in await controller.refresh(current, vm: vm) }
              }
              .disabled(busy)
            }
          } else if consent.needsSetup == true {
            Text("Starting voicemail…").foregroundStyle(.secondary)
          }
          if consent.needsSetup != true {
            options(consent)
          }
        }
      }
    }
    .font(.callout)
    .sheet(isPresented: $editingLabel) {
      VoicemailLabelEditor(vm: vm, name: $labelDraft)
    }
    .onChange(of: target.key) {
      editingLabel = false
      reset()
    }
    .onChange(of: controller.consent(target)) { reset() }
    .onChange(of: target.blocker(vm)) { if target.blocker(vm) != nil { endInteraction() } }
    .onChange(of: controller.progress[target.key]?.uncertainReference) {
      confirmRetry = nil
      if operationIssue == .resolve { operationIssue = nil }
    }
    .onChange(of: controller.progress[target.key]?.needsReview) { player.stop() }
    .onChange(of: expanded) { if !expanded { endInteraction() } }
    .onDisappear { reset() }
  }

  private func options(_ consent: VoicemailCopyConsent) -> some View {
    let progress = controller.progress[target.key]
    let needsReview = progress?.needsReview != nil || progress?.uncertainReference != nil
    return DisclosureGroup(
      needsReview ? "Review voicemail" : "Advanced voicemail options", isExpanded: $expanded
    ) {
      VStack(alignment: .leading, spacing: 8) {
        Toggle(
          "Review recordings to include audio",
          isOn: Binding(
            get: { consent.reviewAudio },
            set: { value in
              controller.changeReview(target, audio: value)
              run { current, _ in await controller.refresh(current, vm: vm) }
            }))
        if let progress {
          Text(
            VoicemailFlowStatus.copySummary(
              sent: progress.confirmed, pending: progress.pending, partial: progress.isPartial))
          if let detail = VoicemailFlowStatus.transcriptOnlySummary(progress.withheld) {
            Text(detail).foregroundStyle(.secondary)
          }
          if progress.hasMore {
            Text("Mac Relay checks older voicemail in batches.").foregroundStyle(.secondary)
          }
          if let reference = progress.uncertainReference {
            uncertainty(
              .init(targetKey: target.key, revision: consent.revision, reference: reference))
          }
          if let review = progress.needsReview { reviewControls(review) }
        }
        history(consent)
        if let operationIssue {
          Label(operationIssue.recovery, systemImage: "info.circle")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Button("Check now") { run { current, _ in await controller.refresh(current, vm: vm) } }
      }.padding(.top, 6).disabled(busy)
    }
    .onChange(of: needsReview, initial: true) { _, value in
      if value { expanded = true }
    }
  }

  private func endInteraction() {
    session = UUID()
    confirmRetry = nil
    operationIssue = nil
    player.stop()
  }

  private func reset() {
    preview = nil
    lastBatch = nil
    endInteraction()
  }

  private func run(
    _ operation: VoicemailReviewAction? = nil,
    _ action: @escaping @MainActor (VoicemailGmailController.Target, UUID) async throws -> Void
  ) {
    guard !busy else { return }
    let captured = target
    let original = session
    busy = true
    if operation != nil { operationIssue = nil }
    Task {
      defer { busy = false }
      guard operation == nil || session == original else { return }
      do { try await action(captured, original) } catch {
        if session == original { operationIssue = operation }
      }
    }
  }
}

extension VoicemailGmailSettings {
  @ViewBuilder
  private func history(_ consent: VoicemailCopyConsent) -> some View {
    if let preview {
      Text(
        VoicemailFlowStatus.historySummary(
          count: preview.count, waiting: preview.waiting, bytes: preview.estimatedBytes,
          reviewAudio: consent.reviewAudio)
      ).fixedSize(horizontal: false, vertical: true)
      if preview.hasMore {
        Text("This is one batch. You can review older voicemail separately.")
          .foregroundStyle(.secondary)
      }
      ViewThatFits(in: .horizontal) {
        HStack { historyActions(consent, preview: preview) }.fixedSize()
        VStack(alignment: .leading) { historyActions(consent, preview: preview) }
      }
    } else {
      Button(lastBatch == nil ? "Preview earlier voicemails…" : "Preview next batch…") {
        loadPreview(consent, after: lastBatch)
      }
    }
  }

  @ViewBuilder
  private func historyActions(_ consent: VoicemailCopyConsent, preview: VoicemailHistoryPreview)
    -> some View
  {
    if preview.count > 0 {
      Button(preview.hasMore ? "Copy this batch" : "Copy earlier voicemails") {
        run(.approve) { current, original in
          let archive = try await controller.archive(current)
          let check = controller.recheck(current, vm: vm, consent: consent)
          guard await check(), session == original else {
            throw VoicemailGmailArchive.Failure.expired
          }
          try await archive.approve(preview, consent: consent)
          guard session == original, controller.consent(current) == consent else { return }
          self.preview = nil
          lastBatch = preview.hasMore ? preview : nil
          await controller.refresh(current, vm: vm)
        }
      }
    }
    if preview.hasMore {
      Button(preview.count > 0 ? "Skip to older voicemail" : "Check older voicemail") {
        loadPreview(consent, after: preview)
      }
    }
    Button("Cancel") {
      self.preview = nil
      lastBatch = nil
      operationIssue = nil
    }
  }

  private func loadPreview(
    _ consent: VoicemailCopyConsent, after previous: VoicemailHistoryPreview?
  ) {
    run(.preview) { current, original in
      let check = controller.recheck(current, vm: vm, consent: consent)
      let result = try await controller.archive(current).preview(
        consent: consent, after: previous, allowed: check)
      guard await check(), session == original else { return }
      preview = result
    }
  }

  @ViewBuilder
  private func uncertainty(_ delivery: VoicemailRetryConfirmation) -> some View {
    Text("Gmail didn’t confirm this copy. Before retrying, search Gmail for")
    Text("rfc822msgid:\(delivery.reference)@voicemail.mac-relay.invalid").textSelection(.enabled)
    HStack {
      Button("Don’t retry") { resolve(delivery, missing: false) }
      Button("Retry missing copy…") { confirmRetry = delivery }
        .alert(item: $confirmRetry) { pending in
          Alert(
            title: Text("Have you checked Gmail?"),
            message: Text("An earlier copy may still arrive. Retrying could create a duplicate."),
            primaryButton: .default(Text("I confirmed it’s missing")) {
              resolve(pending, missing: true)
            },
            secondaryButton: .cancel())
        }
    }
  }

  private func resolve(_ delivery: VoicemailRetryConfirmation, missing: Bool) {
    run(.resolve) { current, original in
      let archive = try await controller.archive(current)
      guard session == original, expanded, current.blocker(vm) == nil,
        !vm.googleBusy, !vm.isAuthenticating,
        delivery.matches(
          key: current.key, revision: controller.consent(current)?.revision,
          reference: controller.progress[current.key]?.uncertainReference)
      else { throw VoicemailGmailArchive.Failure.expired }
      try await archive.markReviewed(reference: delivery.reference, confirmedMissing: missing)
      await controller.refresh(current, vm: vm)
    }
  }

  @ViewBuilder
  private func reviewControls(_ review: VoicemailAudioReview) -> some View {
    Text(
      "Check the recording from \(review.date.formatted()) for passwords, codes and other private speech."
    )
    Button("Listen on this Mac") {
      run(.listen) { current, original in
        let data = try await controller.archive(current).playback(review)
        guard session == original, current.blocker(vm) == nil, expanded,
          controller.progress[current.key]?.needsReview == review
        else { return }
        try player.play(data, review: review)
      }
    }
    Button("I checked the recording. Include audio") {
      decide(review, digest: player.approvedDigest)
    }.disabled(player.completed != review)
    Button("Copy transcripts only") { decide(review, digest: nil) }
  }

  private func decide(_ review: VoicemailAudioReview, digest: Data?) {
    player.stop()
    run(.decide) { current, original in
      let archive = try await controller.archive(current)
      guard session == original, expanded, current.blocker(vm) == nil,
        controller.progress[current.key]?.needsReview == review
      else { return }
      await archive.decide(review, approvedDigest: digest)
      await controller.refresh(current, vm: vm)
    }
  }
}

@MainActor
private final class VoicemailReviewPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
  @Published var completed: VoicemailAudioReview?
  private var review: VoicemailAudioReview?
  private var player: AVAudioPlayer?
  private(set) var approvedDigest: Data?

  func play(_ data: Data, review: VoicemailAudioReview) throws {
    stop()
    let sound = try AVAudioPlayer(data: data)
    sound.delegate = self
    self.review = review
    player = sound
    approvedDigest = Data(SHA256.hash(data: data))
    guard sound.play() else {
      stop()
      throw CocoaError(.fileReadCorruptFile)
    }
  }

  func stop() {
    player?.stop()
    player = nil
    completed = nil
    review = nil
    approvedDigest = nil
  }

  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    let identity = ObjectIdentifier(player)
    Task { @MainActor in
      guard let current = self.player, ObjectIdentifier(current) == identity else { return }
      if flag { self.completed = self.review }
      self.player = nil
    }
  }
}
