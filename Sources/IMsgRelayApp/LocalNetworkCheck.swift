import Foundation
import RelayCore
import SwiftUI

/// Presentation history only. A past Bonjour check cannot authorize network operations
/// or prove a particular server is reachable. Never prompt as part of a health refresh.
struct LocalNetworkCheck {
  private static let key = "localNetworkLastSuccessfulCheck"
  private let defaults: UserDefaults
  private(set) var isChecking = false
  private(set) var lastSuccess: Date?
  private(set) var result: LocalNetworkPermissionState?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    lastSuccess = defaults.object(forKey: Self.key) as? Date
  }

  mutating func begin() -> Bool {
    guard !isChecking else { return false }
    isChecking = true
    return true
  }

  mutating func finish(_ state: LocalNetworkPermissionState, now: Date = Date()) {
    guard isChecking else { return }
    isChecking = false
    result = state
    switch state {
    case .granted:
      lastSuccess = now
      defaults.set(now, forKey: Self.key)
    case .denied:
      lastSuccess = nil
      defaults.removeObject(forKey: Self.key)
    case .unknown:
      break
    }
  }

  enum Indicator { case neutral, passed, blocked }

  var indicator: Indicator {
    if isChecking || result == .unknown { return .neutral }
    if result == .denied { return .blocked }
    return lastSuccess == nil ? .neutral : .passed
  }

  var title: String {
    if isChecking { return "Local Network · Checking…" }
    if result == .denied { return "Local Network · Blocked. Allow Mac Relay in System Settings." }
    if let lastSuccess {
      let date = lastSuccess.formatted(date: .abbreviated, time: .shortened)
      let prefix = result == .unknown ? "Check inconclusive. " : ""
      return "Local Network · \(prefix)Last passed \(date)"
    }
    if result == .unknown { return "Local Network · Couldn’t verify. Try again when connected." }
    return "Local Network · Optional for local servers"
  }
}

struct LocalNetworkCheckRow: View {
  let check: LocalNetworkCheck
  let run: () -> Void
  let settings: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        status.fixedSize()
        Spacer(minLength: 0)
        actions
      }
      VStack(alignment: .leading, spacing: 6) {
        status.fixedSize(horizontal: false, vertical: true)
        actions
      }
    }
  }

  private var status: some View {
    HStack(spacing: 10) {
      Group {
        switch check.indicator {
        case .neutral: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .blocked: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        }
      }.accessibilityHidden(true)
      Text(check.title).font(.callout)
    }
  }

  private var actions: some View {
    HStack {
      Button(check.lastSuccess == nil ? "Check LAN" : "Check again", action: run)
        .disabled(check.isChecking)
        .accessibilityLabel("Check Local Network access")
      if check.indicator == .blocked {
        Button("Open Settings", action: settings)
      }
    }
    .controlSize(.small)
    .fixedSize()
  }
}
