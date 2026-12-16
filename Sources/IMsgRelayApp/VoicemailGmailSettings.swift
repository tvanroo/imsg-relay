import AVFoundation
import CryptoKit
import IMsgRelayCore
import RelayReadModel
import SwiftUI

struct VoicemailGmailSettings: View {
  @ObservedObject var vm: RelayViewModel
  let account: GoogleDestination?
  @ObservedObject private var controller = VoicemailGmailController.shared
  @State private var expanded = false
  @State private var audio = false
  @State private var busy = false
  @State private var preview: VoicemailHistoryPreview?
  @State private var operationIssue: String?
  @State private var confirmRetry = false
  @StateObject private var player = VoicemailReviewPlayer()

  private var target: VoicemailGmailController.Target {
    .init(account: account, config: account?.config ?? vm.config)
  }

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      VStack(alignment: .leading, spacing: 8) {
        Text(
          "Gmail keeps a separate copy under the Voicemail label, even after you delete the original. Assistants with Gmail access can see it outside Mac Relay permissions."
        )
        .fixedSize(horizontal: false, vertical: true)
        if let blocker = target.blocker(vm) {
          Label(blocker, systemImage: "pause.circle").foregroundStyle(.orange)
        }
        if let consent = controller.consent(target) {
          Text(
            "Copying from \(consent.since.formatted()) · \(consent.reviewAudio ? "Review audio individually" : "Transcripts only")"
          )
          if let progress = controller.progress[target.key] {
            Text("\(progress.confirmed) confirmed · \(progress.pending) pending")
            if progress.withheld > 0 {
              Text(
                "\(progress.withheld) saved without audio. The recording was unavailable, unsafe or declined."
              )
            }
            if let reference = progress.uncertainReference {
              uncertainty(reference)
            }
            if let review = progress.needsReview, target.blocker(vm) == nil {
              reviewControls(review)
            }
          }
          HStack {
            Button("Stop copying") {
              let captured = target
              reset()
              Task { await controller.disable(captured) }
            }
            Button("Check now") { run { current in await controller.refresh(current, vm: vm) } }
              .disabled(target.blocker(vm) != nil)
            if busy { ProgressView().controlSize(.small) }
          }
          history(consent).disabled(target.blocker(vm) != nil)
        } else {
          Toggle("Review each recording before attaching audio", isOn: $audio)
          Text(
            audio
              ? "Listen to the whole recording and check for sensitive information before approving each attachment. Unsafe or unavailable recordings stay out of Gmail."
              : "Includes Whisper first and Apple separately when available."
          )
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Button("Copy new voicemails to Gmail") {
            run { current in await controller.enable(current, vm: vm, audio: audio) }
          }.disabled(target.blocker(vm) != nil)
        }
        if let message = operationIssue ?? controller.issues[target.key] {
          Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
      }
      .font(.callout).padding(.top, 6)
    } label: {
      Text("Voicemail · \(controller.consent(target) == nil ? "Off" : "Enabled")")
    }
    .onChange(of: target.key) { reset() }
    .onChange(of: controller.consent(target)) { reset() }
    .onChange(of: target.blocker(vm)) { if target.blocker(vm) != nil { player.stop() } }
    .onChange(of: controller.progress[target.key]?.needsReview) { player.stop() }
    .onChange(of: expanded) { if !expanded { reset() } }
    .onDisappear { reset() }
  }

  private func reset() {
    audio = false
    preview = nil
    operationIssue = nil
    player.stop()
  }

  private func run(
    _ action: @escaping @MainActor (VoicemailGmailController.Target) async throws -> Void
  ) {
    guard !busy else { return }
    let captured = target
    busy = true
    operationIssue = nil
    Task {
      defer { busy = false }
      do { try await action(captured) } catch {
        operationIssue =
          "Couldn’t finish. Check access to Phone, local storage and the account, then try again."
      }
    }
  }

  @ViewBuilder
  private func history(_ consent: VoicemailCopyConsent) -> some View {
    if let preview {
      let size = ByteCountFormatter.string(fromByteCount: preview.estimatedBytes, countStyle: .file)
      Text(
        "\(preview.count) earlier voicemails · About \(size) · \(consent.reviewAudio ? "Review each recording" : "Transcripts only")"
      )
      HStack {
        Button("Copy earlier voicemails") {
          run { current in
            guard controller.consent(current) == consent, current.blocker(vm) == nil else { return }
            try await controller.archive(current).approve(preview, consent: consent)
            self.preview = nil
            await controller.refresh(current, vm: vm)
          }
        }.disabled(preview.count == 0)
        Button("Cancel") { self.preview = nil }
      }
    } else {
      Button("Preview earlier voicemails…") {
        run { current in
          preview = try await controller.archive(current).preview(
            consent: consent, allowed: controller.recheck(current, vm: vm, consent: consent))
        }
      }
    }
  }

  @ViewBuilder
  private func uncertainty(_ reference: String) -> some View {
    Text("Gmail didn’t confirm an insert. Check the label before retrying. Search Gmail for")
    Text("rfc822msgid:\(reference)@voicemail.mac-relay.invalid").textSelection(.enabled)
    HStack {
      Button("Don’t retry") { resolve(reference, missing: false) }
      Button("Retry missing copy…") { confirmRetry = true }
        .alert("Have you checked Gmail?", isPresented: $confirmRetry) {
          Button("Cancel", role: .cancel) {}
          Button("I confirmed it’s missing") { resolve(reference, missing: true) }
        } message: {
          Text("An earlier copy may still arrive. Retrying could create a duplicate.")
        }
    }
  }

  private func resolve(_ reference: String, missing: Bool) {
    run { current in
      try await controller.archive(current).markReviewed(
        reference: reference, confirmedMissing: missing)
      await controller.refresh(current, vm: vm)
    }
  }

  @ViewBuilder
  private func reviewControls(_ review: VoicemailAudioReview) -> some View {
    Text(
      "Check the recording from \(review.date.formatted()) for passwords, codes and other private speech."
    )
    Button("Listen on this Mac") {
      run { current in
        let data = try await controller.archive(current).playback(review)
        guard current.blocker(vm) == nil, expanded,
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
    run { current in
      try await controller.archive(current).decide(review, approvedDigest: digest)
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
