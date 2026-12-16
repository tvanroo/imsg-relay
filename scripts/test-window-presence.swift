// Run in a signed-in macOS session from the repository root.
// swiftc -parse-as-library Sources/IMsgRelayApp/WindowPresence.swift scripts/test-window-presence.swift -o .build/test-window-presence
// .build/test-window-presence
// No relay, sign-in, window contents or user databases are involved.
import AppKit

@main
struct WindowPresenceSmokeTest {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let delegate = WindowPresence()
    func window() -> NSWindow {
      let w = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 180, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      w.isReleasedWhenClosed = false
      w.alphaValue = 0.01
      delegate.observe(w)
      return w
    }
    let main = window()
    let guide = window()
    func check(_ policy: NSApplication.ActivationPolicy, _ message: String) {
      RunLoop.current.run(until: Date().addingTimeInterval(0.15))
      guard app.activationPolicy() == policy else {
        print("FAIL " + message)
        exit(1)
      }
      print("PASS " + message)
    }
    check(.accessory, "startup")
    delegate.prepareToOpen()
    main.makeKeyAndOrderFront(nil)
    check(.regular, "open")
    delegate.prepareToOpen()
    guide.makeKeyAndOrderFront(nil)
    main.close()
    check(.regular, "guide remains")
    guide.close()
    check(.accessory, "last close")
    delegate.reopen = { main.makeKeyAndOrderFront(nil) }
    _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
    check(.regular, "reopen")
    delegate.prepareToOpen()
    guide.makeKeyAndOrderFront(nil)
    guide.close()
    check(.regular, "main remains")
    main.close()
    check(.accessory, "second close")
    precondition(!delegate.applicationShouldTerminateAfterLastWindowClosed(app))
  }
}
