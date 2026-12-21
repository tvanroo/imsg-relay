#if os(macOS)
  import SwiftUI
  #if !PHONE_STAGING
    import RelayReadModel
  #endif

  /// The application owns the receiver. Closing or navigating away from Phones has no effect.
  @MainActor final class PhoneReceiver: ObservableObject {
    static let shared = PhoneReceiver()
    let registry = PhoneRegistry()
    @Published private(set) var phones: [PhoneGrant] = []
    @Published var error: String?
    @Published var state: [String: String] = [:]
    private var lastSweep = Date.distantPast
    private var loop: Task<Void, Never>?
    private var client: AndroidBridge?

    func bridge() throws -> AndroidBridge {
      if let client { return client }
      let value = try AndroidBridge(root: registry.root)
      client = value
      return value
    }

    func start() {
      guard loop == nil else { return }
      reload()
      loop = Task {
        while !Task.isCancelled {
          reload()
          if Date.now.timeIntervalSince(lastSweep) > 60 {
            lastSweep = Date()
            let registry = registry
            let saved = phones
            do {
              try await Task.detached(priority: .utility) {
                for phone in saved {
                  for category in PhoneCategory.allCases
                  where (phone.retentionDays?[category.rawValue] ?? 0) > 0 {
                    _ = try registry.history(phone, category: category, purge: true)
                  }
                }
              }.value
            } catch { self.error = "Could not finish expiring phone history." }
          }
          var delivered = false
          for phone in phones where phone.receiving && !phone.intake.isEmpty {
            do {
              let source = try await bridge().receive(from: phone)
              if source != nil {
                delivered = true
                state[phone.id] =
                  "Last delivery " + Date.now.formatted(date: .omitted, time: .standard)
              } else if state[phone.id]?.hasPrefix("Last delivery") != true {
                state[phone.id] = "Connected · up to date"
              }
            } catch AndroidBridge.Failure.denied {
              state[phone.id] = "An unapproved item is held for this phone"
            } catch {
              state[phone.id] = "Waiting for staging · retrying automatically"
            }
          }
          try? await Task.sleep(for: .seconds(delivered ? 1 : 10))
        }
      }
    }

    func reload() {
      do {
        let saved = try registry.load()
        if phones != saved { phones = saved }
      } catch {
        phones = []
        self.error = "Could not load phone permissions. Receiving is paused."
      }
    }

    func change(_ id: String, _ mutation: (inout PhoneGrant) -> Void) {
      do {
        guard var grant = try registry.load().first(where: { $0.id == id }) else { return }
        mutation(&grant)
        grant.shared.formIntersection(grant.intake)
        if !grant.shared.contains("android_photos") { grant.previews = false }
        if grant.intake.isEmpty { grant.receiving = false }
        try registry.update(grant)
        reload()
        error = nil
      } catch { self.error = "Could not save permissions. Check access to the staging folder." }
    }
  }

  struct AndroidStagingCard: View {
    @ObservedObject var receiver = PhoneReceiver.shared
    @ObservedObject var mcpVM: RelayMCPViewModel
    @State private var viewing: PhoneGrant?
    @State private var pairing = false
    @State private var selected: String?
    private let sources = [
      ("android_shared_text", "Shared text (including RCS)", "text.bubble"),
      ("android_sms", "SMS", "message"), ("android_photos", "Pictures", "photo"),
      ("android_location", "Location", "location"),
      ("android_activity", "Device activity", "battery.75"),
    ]

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          HStack {
            Text("Phones").font(.largeTitle.bold())
            Spacer()
            Button {
              pairing = true
            } label: {
              Label("Pair a phone", systemImage: "qrcode")
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
          }
          Text(
            "Mac Relay receives in the background while the app runs. Closing this window keeps it running. Quit to stop all receiving."
          )
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          if let error = receiver.error { Text(error).foregroundStyle(.red) }
          if receiver.phones.isEmpty {
            ContentUnavailableView(
              "No paired phones", systemImage: "iphone",
              description: Text(
                "Pair an Android phone to choose which items it can send to this Mac."))
          }
          ForEach(receiver.phones) { phone in
            GroupBox {
              VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                  Image(systemName: "iphone").font(.title).foregroundStyle(.teal)
                  VStack(alignment: .leading, spacing: 4) {
                    Text(phone.name).font(.headline)
                    if phone.parentPolicy != nil {
                      Label("Parent managed", systemImage: "lock").font(.caption)
                    }
                    Text(
                      String(phone.id.prefix(10)) + "  ·  "
                        + (phone.receiving ? receiver.state[phone.id] ?? "Connecting…" : "Paused")
                    )
                    .foregroundStyle(.secondary).font(.callout)
                  }
                  Spacer()
                  Toggle(
                    "Receive",
                    isOn: Binding(
                      get: { phone.receiving },
                      set: { value in
                        receiver.change(phone.id) { $0.receiving = value }
                      })
                  ).toggleStyle(.switch).disabled(phone.intake.isEmpty || phone.parentPolicy != nil)
                }
                DisclosureGroup(
                  isExpanded: Binding(
                    get: { selected == phone.id }, set: { selected = $0 ? phone.id : nil })
                ) {
                  VStack(alignment: .leading, spacing: 12) {
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 38, verticalSpacing: 12) {
                      GridRow {
                        Text("Source")
                        Text("Receive on Mac")

                      }.font(.headline)
                      ForEach(sources, id: \.0) { source, title, icon in
                        GridRow {
                          Label(title, systemImage: icon)
                          Toggle("Receive " + title, isOn: flag(phone, source))
                            .labelsHidden()

                        }
                      }
                    }
                    Text(
                      "Pausing stops intake and assistant reads. Removing a source also clears its assistant permissions. RCS requires manual sharing."
                    )
                    .font(.callout).foregroundStyle(.secondary).fixedSize(
                      horizontal: false, vertical: true)
                  }.padding(.top, 8).disabled(phone.parentPolicy != nil)
                } label: {
                  Text(
                    "Permissions · \(phone.intake.count) received sources"
                  )
                }
                HStack {
                  Button("View history…") { viewing = phone }.buttonStyle(.borderedProminent)
                  Spacer()
                  Picker(
                    "Role on Mac",
                    selection: Binding(
                      get: { phone.role ?? "Personal" },
                      set: { role in receiver.change(phone.id) { $0.role = role } })
                  ) {
                    ForEach(["Personal", "Kid’s phone", "Work"], id: \.self) { Text($0) }
                  }.fixedSize().disabled(phone.parentPolicy != nil)
                }
                PhoneFlows(receiver: receiver, vm: mcpVM, phone: phone, sources: sources)

              }.padding(12)
            }
          }
        }.padding(24).frame(maxWidth: 820, alignment: .leading)
      }.onAppear { receiver.start() }
        .sheet(item: $viewing) { PhoneViewer(receiver: receiver, id: $0.id) }
        .sheet(isPresented: $pairing) { PairPhoneSheet(receiver: receiver) }
    }

    private func flag(_ phone: PhoneGrant, _ source: String) -> Binding<Bool> {
      Binding(
        get: { phone.intake.contains(source) },
        set: { enabled in
          receiver.change(phone.id) { value in
            if enabled {
              value.intake.insert(source)
            } else {
              value.intake.remove(source)
            }
          }
        })
    }
  }

  private struct PairPhoneSheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var receiver: PhoneReceiver
    @State private var qr: NSImage?
    @State private var code = ""
    @State private var name = ""
    @State private var message = "Creating a five-minute pairing code…"
    @State private var busy = false

    var body: some View {
      VStack(spacing: 16) {
        Text("Pair an Android phone").font(.title2.bold())
        if let qr {
          Image(nsImage: qr).interpolation(.none).resizable().frame(width: 300, height: 300)
        }
        Text(message).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        if !code.isEmpty {
          Text(code).font(.title.monospaced())
          TextField("Phone name", text: $name).textFieldStyle(.roundedBorder)
        }
        HStack {
          Button("Cancel") { dismiss() }.disabled(busy)
          Spacer()
          Button(code.isEmpty ? "Check phone" : "Codes match · Approve") {
            busy = true
            Task {
              defer { busy = false }
              do {
                if code.isEmpty {
                  code = try await receiver.bridge().review().code
                  message = "Compare the code on both devices before approving."
                } else {
                  try await receiver.bridge().approve(
                    code,
                    name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48)))
                  receiver.reload()
                  dismiss()
                }
              } catch {
                message =
                  "Check the scan and connection. If the QR has expired, cancel and pair again."
              }
            }
          }.disabled(
            qr == nil || busy
              || (!code.isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          ).buttonStyle(.borderedProminent)
        }
      }.padding(26).frame(width: 450).task {
        do {
          qr = NSImage(data: try await receiver.bridge().begin())
          message =
            "In Relay Staging, choose Scan Mac QR. Check the phone here, then confirm approval on Android."
        } catch { message = "Could not start pairing. Check the staging service and Keychain." }
      }
    }
  }
#endif
