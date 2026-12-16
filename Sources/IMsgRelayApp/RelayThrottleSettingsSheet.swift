import RelayCore
import SwiftUI

struct RelayThrottleSettingsSheet: View {
  @ObservedObject var vm: RelayViewModel
  @Environment(\.dismiss) private var dismiss

  @State private var draft: RelayThrottleConfig

  init(vm: RelayViewModel) {
    self.vm = vm
    _draft = State(initialValue: vm.multiConfig.throttle)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        RelayIconBadge(systemImage: "speedometer", tint: .purple, size: 38)
        VStack(alignment: .leading, spacing: 2) {
          Text("Rate Limits, Power & Schedule Guardrails")
            .font(.headline)
          Text("Prevent NAS/server saturation and pause heavy backfills cleanly.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        RelayPill(
          text: SystemPowerMonitor.isOnBatteryPower() ? "On Battery" : "AC Power",
          tint: SystemPowerMonitor.isOnBatteryPower() ? .orange : .green,
          systemImage: SystemPowerMonitor.isOnBatteryPower()
            ? "battery.50percent" : "powerplug.fill"
        )
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          RelayCard(
            title: "Throughput & Bandwidth Throttling",
            subtitle:
              "Applies to Photos & archival batch transfers (live priority stays responsive).",
            systemImage: "gauge.with.dots.needle.67percent",
            tint: .blue
          ) {
            HStack(spacing: 14) {
              VStack(alignment: .leading, spacing: 4) {
                Text("Max Items / Minute")
                  .font(.caption.weight(.medium))
                  .foregroundStyle(.secondary)
                Picker("", selection: $draft.maxItemsPerMinute) {
                  Text("Unlimited").tag(0)
                  Text("15 / min").tag(15)
                  Text("30 / min").tag(30)
                  Text("60 / min").tag(60)
                  Text("120 / min").tag(120)
                  Text("240 / min").tag(240)
                }
                .labelsHidden()
              }

              VStack(alignment: .leading, spacing: 4) {
                Text("Upload Bandwidth Cap")
                  .font(.caption.weight(.medium))
                  .foregroundStyle(.secondary)
                Picker("", selection: $draft.maxUploadMBPerSecond) {
                  Text("Unlimited").tag(0.0)
                  Text("5 MB/s").tag(5.0)
                  Text("15 MB/s").tag(15.0)
                  Text("30 MB/s").tag(30.0)
                  Text("60 MB/s").tag(60.0)
                  Text("120 MB/s").tag(120.0)
                }
                .labelsHidden()
              }

              VStack(alignment: .leading, spacing: 4) {
                Text("Batch Cooldown")
                  .font(.caption.weight(.medium))
                  .foregroundStyle(.secondary)
                Picker("", selection: $draft.batchCooldownSeconds) {
                  Text("None").tag(0.0)
                  Text("2 sec").tag(2.0)
                  Text("5 sec").tag(5.0)
                  Text("15 sec").tag(15.0)
                  Text("30 sec").tag(30.0)
                }
                .labelsHidden()
              }
            }

            Stepper(
              "Max Concurrent Uploads: \(draft.maxConcurrentUploads)",
              value: $draft.maxConcurrentUploads,
              in: 1...8
            )
            .font(.callout)
          }

          RelayCard(
            title: "Power & Battery Guardrails",
            subtitle:
              "Checkpoints are marked cleanly interrupted so jobs resume without trip-wire lockouts.",
            systemImage: "battery.100percent.bolt",
            tint: .green
          ) {
            Toggle(
              "Pause heavy backfills when running on Battery Power",
              isOn: $draft.pauseOnBatteryPower
            )
            Toggle(
              "Pause heavy backfills when macOS Low Power Mode is active",
              isOn: $draft.pauseInLowPowerMode
            )
            if SystemPowerMonitor.isLowPowerModeEnabled() {
              RelayPill(
                text: "macOS Low Power Mode is currently ON",
                tint: .orange,
                systemImage: "exclamationmark.triangle.fill"
              )
            }
          }
          .font(.callout)

          RelayCard(
            title: "Quiet Hours Schedule",
            subtitle: "Supports overnight windows (e.g. 22:00 to 07:00).",
            systemImage: "moon.stars.fill",
            tint: .indigo
          ) {
            Toggle("Pause heavy backfills during Quiet Hours", isOn: $draft.quietHoursEnabled)
              .font(.callout)

            if draft.quietHoursEnabled {
              HStack(spacing: 16) {
                Picker("Start", selection: $draft.quietHoursStartHour) {
                  ForEach(0..<24, id: \.self) { h in
                    Text(String(format: "%02d:00", h)).tag(h)
                  }
                }
                .frame(width: 150)

                Picker("End", selection: $draft.quietHoursEndHour) {
                  ForEach(0..<24, id: \.self) { h in
                    Text(String(format: "%02d:00", h)).tag(h)
                  }
                }
                .frame(width: 150)
                Spacer()
              }
            }
          }

          RelayCard(
            title: "Retry & Backoff Policy",
            systemImage: "arrow.trianglehead.2.counterclockwise.rotate.90",
            tint: .orange
          ) {
            HStack(spacing: 16) {
              Stepper(
                "Max Retries: \(draft.maxRetryAttempts)",
                value: $draft.maxRetryAttempts,
                in: 1...20
              )
              .font(.callout)

              Spacer()

              Picker("Base Backoff", selection: $draft.retryBaseDelaySeconds) {
                Text("1 sec").tag(1.0)
                Text("2 sec").tag(2.0)
                Text("5 sec").tag(5.0)
                Text("10 sec").tag(10.0)
              }
              .frame(width: 180)
            }
          }
        }
        .padding(20)
      }
      .background(Color(nsColor: .windowBackgroundColor))

      Divider()

      HStack(spacing: 10) {
        Button("Reset Defaults") {
          draft = RelayThrottleConfig()
        }
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save Guardrails") {
          vm.updateThrottleConfig(draft)
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)
    }
    .frame(width: 560, height: 610)
  }
}
