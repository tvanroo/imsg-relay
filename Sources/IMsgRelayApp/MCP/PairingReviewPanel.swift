import AppKit
import SwiftUI

/// A transient panel also works when only the menu bar item is running.
/// It owns no consent state. Closing it leaves the same request in Cloud Bridge.
@MainActor
final class PairingReviewPanel: NSObject, NSWindowDelegate {
  private(set) var window: NSPanel?
  private(set) var displayedID: UUID?
  private let present: (NSPanel) -> Void

  init(
    present: @escaping (NSPanel) -> Void = { panel in
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
      NSApp.requestUserAttention(.informationalRequest)
    }
  ) {
    self.present = present
  }

  func show(_ review: PairingReview, model: RelayMCPViewModel) {
    guard model.incomingReview == review, displayedID != review.id else { return }
    window?.close()
    let panel = NSPanel(
      contentRect: NSRect(
        x: 0, y: 0, width: 570, height: review.request.grantId == nil ? 410 : 660),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    panel.level = .floating
    panel.title = "Mac Relay — Connect an assistant"
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    panel.hidesOnDeactivate = false
    panel.worksWhenModal = true
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.contentMinSize = NSSize(width: 360, height: 260)
    panel.contentView = NSHostingView(rootView: PairingPanelContent(review: review, model: model))
    panel.delegate = self
    panel.center()
    window = panel
    displayedID = review.id
    present(panel)
  }

  func reopen(_ review: PairingReview, model: RelayMCPViewModel) {
    guard model.pendingAssistantApproval == review else { return }
    if displayedID == review.id, let window {
      present(window)
    } else {
      show(review, model: model)
    }
  }

  func dismiss(_ review: PairingReview) {
    guard displayedID == review.id else { return }
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    guard let closing = notification.object as? NSPanel, closing === window else { return }
    window = nil
    displayedID = nil
  }
}

private struct PairingPanelContent: View {
  let review: PairingReview
  @ObservedObject var model: RelayMCPViewModel

  var body: some View {
    VStack(spacing: 12) {
      if model.incomingReview == review {
        ScrollView {
          CloudIncomingPairRequestCard(review: review, mcpVM: model, showsActions: false)
        }
        PairingDecisionActions(review: review, mcpVM: model)
          .controlSize(.large).frame(maxWidth: .infinity, alignment: .trailing)
      } else if model.browserHandoff == review, let step = model.browserStep {
        ScrollView { BrowserPairingNotice(step: step) }
        Button("Hide window") { model.pairingPanel?.dismiss(review) }
          .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .padding(16)
    .background(Color(nsColor: .windowBackgroundColor))
  }
}

struct BrowserPairingNotice: View {
  let step: BrowserPairingStep

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("Step 2 of 2 · Finish in your browser", systemImage: "safari")
        .font(.headline).foregroundStyle(Color.accentColor)
      if let problem = step.partialMessage {
        Text(problem).foregroundStyle(.orange)
        Text("To continue with limited access, press **Connect** in your browser.")
      } else if step.accessApproved {
        Text("Access approved. Return to your browser and press **Connect** to finish.")
      } else {
        Text(
          "Return to the Mac Relay tab, choose your sources, then select **\(step.connectAction)**."
        )
      }
      Text("Your assistant will appear in AI Assistants after you connect.")
        .foregroundStyle(.secondary)
      HStack(spacing: 4) {
        Image(systemName: "clock").accessibilityHidden(true)
        Text("Time left")
        Text(step.expiresAt, style: .timer).monospacedDigit()
      }
      .font(.callout)
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
  }
}

struct ApprovalReminder: View {
  let review: PairingReview
  @ObservedObject var model: RelayMCPViewModel

  var body: some View {
    HStack(spacing: 12) {
      Circle().fill(.orange).frame(width: 10, height: 10).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text("Assistant approval needed").font(.headline)
        Text("Expires in \(model.incomingPairSecondsRemaining)s")
          .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
      }
      Spacer()
      Button("Review request") {
        model.pairingPanel?.reopen(review, model: model)
      }
      .buttonStyle(.borderedProminent)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
    .background(Color.orange.opacity(0.12))
  }
}
