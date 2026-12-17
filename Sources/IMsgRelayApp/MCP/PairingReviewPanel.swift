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
    }
  ) {
    self.present = present
  }

  func show(_ review: PairingReview, model: RelayMCPViewModel) {
    guard model.incomingReview == review, displayedID != review.id else { return }
    window?.close()
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 390),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    panel.title = "Mac Relay — Review connection"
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
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack(spacing: 10) {
          Image(systemName: "macbook.and.iphone")
            .font(.title).foregroundStyle(Color.accentColor).accessibilityHidden(true)
          Text("Mac Relay").font(.title2.bold())
        }
        if model.incomingReview == review {
          CloudIncomingPairRequestCard(review: review, mcpVM: model)
        } else if model.browserHandoff == review {
          Label(RelayMCPViewModel.finishPairingMessage, systemImage: "checkmark.circle.fill")
            .fixedSize(horizontal: false, vertical: true)
          Button("Close") { model.pairingPanel?.dismiss(review) }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(20)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }
}
