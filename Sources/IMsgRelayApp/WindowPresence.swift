import AppKit
import SwiftUI

/// Track only the two document windows. Transient panels, menu extras and
/// updater prompts must never keep a Dock icon alive after the last close.
@MainActor
final class WindowPresence: NSObject, NSApplicationDelegate {
  private let windows = NSHashTable<NSWindow>.weakObjects()
  var reopen: (() -> Void)?

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if !hasOpenWindow, let reopen {
      prepareToOpen()
      reopen()
      return false
    }
    return true
  }

  private var hasOpenWindow: Bool {
    windows.allObjects.contains { $0.isVisible || $0.isMiniaturized }
  }

  func observe(_ window: NSWindow) {
    windows.add(window)
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
    center.addObserver(
      self, selector: #selector(visibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: window)
    center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
    center.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
    center.addObserver(
      self, selector: #selector(opened), name: NSWindow.didBecomeKeyNotification, object: window)
    center.addObserver(
      self, selector: #selector(closing), name: NSWindow.willCloseNotification, object: window)
    if window.isVisible { show(window) }
  }

  private func show(_ window: NSWindow) {
    if NSApp.activationPolicy() != .regular { prepareToOpen() }
  }

  func prepareToOpen() {
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func visibilityChanged(_ event: Notification) {
    if let window = event.object as? NSWindow, window.isVisible,
      window.occlusionState.contains(.visible)
    {
      show(window)
    }
  }

  @objc private func opened(_ event: Notification) {
    if let window = event.object as? NSWindow { show(window) }
  }

  @objc private func closing(_ event: Notification) {
    guard let window = event.object as? NSWindow else { return }
    if !windows.allObjects.contains(where: { $0 !== window && ($0.isVisible || $0.isMiniaturized) })
    {
      NSApp.setActivationPolicy(.accessory)
    }
  }
}

struct ManagedRelayWindow: NSViewRepresentable {
  let presence: WindowPresence

  final class Anchor: NSView {
    weak var presence: WindowPresence?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { presence?.observe(window) }
    }
  }

  func makeNSView(context: Context) -> Anchor {
    let anchor = Anchor()
    anchor.presence = presence
    return anchor
  }

  func updateNSView(_ nsView: Anchor, context: Context) {}
}
