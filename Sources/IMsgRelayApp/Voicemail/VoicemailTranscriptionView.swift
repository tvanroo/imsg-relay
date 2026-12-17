#if os(macOS)
  import AppKit
  import Foundation
  import IMsgCore
  import RelayCore
  import RelayReadModel
  import SwiftUI
  #if canImport(WhisperKit) && arch(arm64)
    @preconcurrency import WhisperKit
  #endif

  private actor LocalWhisper {
    private let model: VoicemailModel
    private var bundle: VoicemailModel.VerifiedBundle?
    #if canImport(WhisperKit) && arch(arm64)
      private var engine: WhisperKit?
    #endif

    init(model: VoicemailModel) { self.model = model }

    func prepare(download: Bool, progress: @Sendable (Int) async -> Void) async throws {
      bundle = try await model.prepareBundle(download: download, progress: progress)
    }

    func release() {
      #if canImport(WhisperKit) && arch(arm64)
        engine = nil
      #endif
    }

    func recognize(_ item: LocalVoicemail) async throws -> String {
      #if canImport(WhisperKit) && arch(arm64)
        guard let bundle, let url = item.audioURL else { throw ReaderError.unavailable }
        _ = try await item.verifiedAudio()
        try Task.checkCancellation()
        if engine == nil {
          let folder = try bundle.checkedURL()
          // A missing/corrupt local tokenizer can otherwise trigger a Hub fallback.
          _ = try await AutoTokenizerWrapper.from(modelFolder: folder)
          let config = WhisperKitConfig(
            modelFolder: folder.path, tokenizerFolder: folder,
            verbose: false, prewarm: true, load: true, download: false)
          _ = try bundle.checkedURL()
          let loaded = try await WhisperKit(config)
          _ = try bundle.checkedURL()
          engine = loaded
        }
        guard let engine else { throw ReaderError.unavailable }
        try Task.checkCancellation()
        let results: [TranscriptionResult] = try await engine.transcribe(audioPath: url.path)
        try Task.checkCancellation()
        return results.map(\.text).joined(separator: " ")
      #else
        throw ReaderError.unsupported
      #endif
    }
  }

  @MainActor
  final class VoicemailTranscriptionController: ObservableObject {
    static let shared = VoicemailTranscriptionController()
    @Published private(set) var status = ""
    @Published private(set) var enabled = false
    @Published private(set) var paused = false
    @Published private(set) var preparing = false
    @Published private(set) var needsRetry = false
    @Published private(set) var progress: VoicemailWorker.Progress?
    private let defaults: UserDefaults
    private let transcripts: VoicemailTranscripts
    private let clearData: @Sendable () throws -> Void
    private let openRetention: @Sendable () throws -> VoicemailRetention?
    private(set) var clearing: Task<Void, Never>?
    private let activation = VoicemailTranscripts.activationKey
    private let clearPending = "voicemail.transcription.clearPending"
    private let pauseKey = "voicemail.transcription.paused"
    private var worker: VoicemailWorker?
    private var modelReady = false
    private var session: LocalWhisper?
    private var preparation: Task<Void, Never>?
    private var processing: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var pressure: DispatchSourceMemoryPressure?
    private var memoryLimited = false
    private var listeners: [DispatchSourceFileSystemObject] = []
    private var wake: NSObjectProtocol?
    private var checkingHistory = false
    private var changed = true
    private var running = false
    private let model: VoicemailModel?

    init(
      defaults: UserDefaults = .standard, transcripts: VoicemailTranscripts = .shared,
      model: VoicemailModel? = try? VoicemailModel.approved(),
      clearData: @escaping @Sendable () throws -> Void = { try VoicemailWorker.clearLocalData() },
      openRetention: @escaping @Sendable () throws -> VoicemailRetention? = {
        try VoicemailRetention.existing()
      }
    ) {
      self.defaults = defaults
      self.transcripts = transcripts
      self.model = model
      self.clearData = clearData
      self.openRetention = openRetention
    }

    var canEnable: Bool {
      !enabled && !preparing && clearing == nil && !defaults.bool(forKey: clearPending)
        && unavailable == nil
    }

    var unavailable: String? {
      guard #available(macOS 26, *) else {
        return "Voicemail needs the Phone app on macOS 26 or later."
      }
      #if canImport(WhisperKit) && arch(arm64)
        guard model != nil else {
          return
            "A verified Whisper model isn’t available in this build. Apple transcripts can still be used."
        }
        return nil
      #else
        return "On-device Whisper requires Apple silicon."
      #endif
    }

    var download: String {
      ByteCountFormatter.string(fromByteCount: Int64(model?.byteCount ?? 0), countStyle: .file)
    }

    func start() {
      guard !running else { return }
      running = true
      if defaults.bool(forKey: clearPending) {
        disable()
        return
      }
      enabled = defaults.object(forKey: activation) is Date
      paused = defaults.bool(forKey: pauseKey)
      guard enabled else { return }
      if unavailable != nil {
        transcripts.setAvailability(.unsupported)
        monitorDeletionOnly()
        return
      }
      prepare(download: false)
    }

    func enable() {
      guard canEnable else { return }
      defaults.set(Date(), forKey: activation)
      enabled = true
      prepare(download: true)
    }

    func retry() {
      guard enabled, !preparing, unavailable == nil else { return }
      if let worker, modelReady {
        Task {
          do {
            try await worker.retry()
            changed = true
            needsRetry = false
          } catch { status = "Couldn’t retry. Check local storage and try again." }
        }
      } else {
        prepare(download: true)
      }
    }

    private func prepare(download: Bool) {
      guard let model, let date = defaults.object(forKey: activation) as? Date else { return }
      preparing = true
      needsRetry = false
      status = "Checking the local model…"
      let engine = session ?? LocalWhisper(model: model)
      session = engine
      preparation = Task {
        defer { if enabled { preparing = false } }
        do {
          if worker == nil {
            let newWorker = try await Task.detached(priority: .utility) { [transcripts] in
              try VoicemailWorker(
                transcripts: transcripts, enabledAt: date, version: model.identifier
              ) { item in
                try await engine.recognize(item)
              }
            }.value
            guard enabled, !Task.isCancelled else {
              try await newWorker.stop()
              return
            }
            worker = newWorker
            await newWorker.setPaused(paused)
            try Task.checkCancellation()
            // A missing or corrupt model must never stop deletion reconciliation.
            startMonitoring(newWorker, engine: engine)
          }
          try await engine.prepare(download: download) { [weak self] bytes in
            await self?.showTransfer(bytes, total: model.byteCount)
          }
          try Task.checkCancellation()
          modelReady = true
          changed = true
        } catch {
          if enabled {
            status =
              "Couldn’t prepare transcription. Check your connection, available storage and unlocked Keychain."
            needsRetry = true
          }
        }
      }
    }

    private func showTransfer(_ bytes: Int, total: Int) {
      status = "Preparing Whisper · \(bytes * 100 / max(1, total))%"
    }

    func setPaused(_ value: Bool) {
      guard enabled, unavailable == nil else { return }
      defaults.set(value, forKey: pauseKey)
      paused = value
      changed = true
      if let worker { Task { await worker.setPaused(value) } }
    }

    func disable() {
      guard clearing == nil else { return }
      transcripts.setAvailability(.clearing)
      needsRetry = false
      enabled = false
      session = nil
      modelReady = false
      defaults.set(true, forKey: clearPending)
      defaults.removeObject(forKey: activation)
      paused = false
      defaults.removeObject(forKey: pauseKey)
      preparation?.cancel()
      processing?.cancel()
      let priorMonitor = monitor
      monitor?.cancel()
      monitor = nil
      pressure?.cancel()
      for listener in listeners { listener.cancel() }
      listeners.removeAll()
      if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
      wake = nil
      status = "Clearing local transcripts…"
      preparing = true
      let prior = preparation
      let priorProcessing = processing
      clearing = Task {
        if let worker { await worker.setPaused(true) }
        await prior?.value
        await priorProcessing?.value
        await priorMonitor?.value
        defer {
          clearing = nil
          preparing = false
        }
        do {
          try await worker?.stop()
          try await Task.detached { [clearData] in try clearData() }.value
          defaults.removeObject(forKey: clearPending)
          transcripts.setAvailability(.automatic)
          worker = nil
          progress = nil
          status = ""
          needsRetry = false
        } catch {
          status = "Local transcripts could not be cleared. Check disk access and try again."
          needsRetry = true
        }
      }
    }

    // Missing model support is distinct from transient download or verification failures.
    // Leave the user's choice in place and keep Apple text available without audio.
    private func monitorDeletionOnly() {
      monitor = Task { [weak self, openRetention] in
        var retention: VoicemailRetention?
        while !Task.isCancelled {
          do {
            if retention == nil {
              retention = try await Task.detached(priority: .utility, operation: openRetention)
                .value
            }
            guard let retention, !Task.isCancelled else { return }
            let more = try await retention.reconcile()
            guard !Task.isCancelled else { return }
            self?.status = ""
            try await Task.sleep(for: .seconds(more ? 1 : 90))
          } catch {
            guard !Task.isCancelled else { return }
            self?.status =
              "Waiting for access to check for deleted voicemail. Mac Relay will retry."
            try? await Task.sleep(for: .seconds(90))
          }
        }
      }
    }
  }

  extension VoicemailTranscriptionController {
    fileprivate func startMonitoring(_ worker: VoicemailWorker, engine: LocalWhisper) {
      let events = DispatchSource.makeMemoryPressureSource(
        eventMask: [.warning, .critical, .normal], queue: .main)
      events.setEventHandler { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.memoryLimited = self.pressure?.data.contains(.normal) != true
        }
      }
      pressure = events
      events.resume()
      wake = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in Task { @MainActor in self?.changed = true } }
      monitor = Task {
        var next = Date.distantPast
        var wasLimited = false
        while !Task.isCancelled {
          let limited = !canProcess
          if !limited && wasLimited { changed = true }
          wasLimited = limited
          await worker.setPaused(paused || limited)
          guard enabled, !Task.isCancelled else { return }
          if changed || Date() >= next {
            changed = false
            attachHints()
            do {
              let more = try await worker.reconcile()
              guard enabled, !Task.isCancelled else { return }
              let current = try await worker.progress()
              guard !Task.isCancelled else { return }
              progress = current
              checkingHistory = more
              next = Date().addingTimeInterval(more ? 0 : 90)
              // A busy Phone store can restart the history scan repeatedly. A job
              // is checked against its live source before and after recognition.
              if modelReady && (!more || current.hasDueWork) {
                scheduleProcessing(worker, engine: engine)
              } else if modelReady && processing == nil && !paused && canProcess {
                status = "Checking earlier voicemail…"
              }
            } catch {
              if Task.isCancelled { return }
              status = "Waiting for access to Phone voicemail. Check Full Disk Access and retry."
              needsRetry = true
              next = Date().addingTimeInterval(30)
            }
          }
          try? await Task.sleep(for: .seconds(1))
        }
      }
    }

    private var canProcess: Bool {
      !memoryLimited
        && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        && !SystemPowerMonitor.isLowPowerModeEnabled() && !SystemPowerMonitor.isOnBatteryPower()
    }

    private func scheduleProcessing(_ worker: VoicemailWorker, engine: LocalWhisper) {
      guard processing == nil else { return }
      processing = Task {
        defer { processing = nil }
        do {
          while !Task.isCancelled && !paused && canProcess {
            status = "Checking for new voicemail…"
            guard try await worker.processOne() else { break }
            progress = try await worker.progress()
          }
          await engine.release()
          guard !Task.isCancelled else { return }
          status =
            paused ? "Paused" : (canProcess ? "Up to date" : "Waiting for power, memory or cooling")
          if let progress, progress.completed + progress.failed < progress.total, !paused,
            canProcess
          {
            status = "Waiting to retry incomplete recordings"
          }
          if checkingHistory && !paused && canProcess { status = "Checking earlier voicemail…" }
          needsRetry = (progress?.failed ?? 0) > 0
        } catch {
          await engine.release()
          guard !Task.isCancelled else { return }
          status = "Couldn’t read voicemail. Check local access and retry."
          needsRetry = true
        }
      }
    }

    private func attachHints() {
      for listener in listeners { listener.cancel() }
      listeners.removeAll()
      let db = VoicemailSource.live.database
      let folder = db.deletingLastPathComponent()
      let directories = [folder.path, folder.appendingPathComponent("Assets").path]
      for path in directories {
        listen(on: SQLiteWatch.openDirectory(path, noFollowAny: true))
      }
      for path in SQLiteWatch.journals(for: db.path) {
        listen(on: SQLiteWatch.openJournal(path, noFollowAny: true))
      }
    }

    private func listen(on fd: Int32) {
      guard fd >= 0 else { return }
      let hint = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
      hint.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.changed = true } }
      hint.setCancelHandler { close(fd) }
      hint.resume()
      listeners.append(hint)
    }
  }

  struct VoicemailTranscriptionView: View {
    @ObservedObject private var controller = VoicemailTranscriptionController.shared
    @State private var confirm = false

    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        Toggle(
          "Transcribe voicemail on this Mac",
          isOn: Binding(
            get: { controller.enabled },
            set: {
              if $0 { controller.enable() } else { confirm = true }
            })
        )
        .disabled(controller.preparing || (!controller.enabled && !controller.canEnable))
        Text(
          controller.unavailable
            ?? ("Downloads \(controller.download) once. Whisper processes new and older voicemail on AC power. "
              + "Encrypted text stays on this Mac and is removed with its voicemail. Gmail copies are separate.")
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !controller.status.isEmpty { Text(controller.status).font(.callout) }
        if let progress = controller.progress {
          ProgressView(
            value: Double(progress.completed + progress.failed),
            total: Double(max(1, progress.total))
          ) {
            Text(
              "\(progress.completed) of \(progress.total) ready · \(progress.failed) unavailable")
          }
        }
        HStack {
          if controller.enabled {
            if !controller.preparing && controller.unavailable == nil {
              Button(controller.paused ? "Resume" : "Pause") {
                controller.setPaused(!controller.paused)
              }
            }
            Button("Turn Off and Clear…", role: .destructive) { confirm = true }
          }
          if controller.needsRetry && !controller.preparing {
            Button("Retry") {
              if controller.enabled { controller.retry() } else { controller.disable() }
            }
          }
        }
      }
      .confirmationDialog(
        "Turn off transcription and clear local Whisper text?", isPresented: $confirm
      ) {
        Button("Turn Off and Clear", role: .destructive) { controller.disable() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          "This stops background work. Your original voicemails, Apple transcripts and saved Gmail copies stay where they are."
        )
      }
    }
  }
#endif
