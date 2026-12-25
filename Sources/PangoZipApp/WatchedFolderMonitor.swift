import Foundation
import OSLog
import PangoZipCore

/// Запись журнала слежения, видимая в настройках.
struct WatchedFolderEvent: Identifiable, Equatable {
  enum Kind: Equatable {
    case extracted(result: String)
    case needsPassword
    case failed(message: String)
    case trashFailed(message: String)
  }

  let id = UUID()
  let date: Date
  let archiveName: String
  let kind: Kind

  var text: String {
    switch kind {
    case .extracted(let result):
      L10n.tr("Извлечён: %1$@ → %2$@", String(describing: archiveName), String(describing: result))
    case .needsPassword:
      L10n.tr("Пропущен, нужен пароль: %1$@", String(describing: archiveName))
    case .failed(let message):
      L10n.tr(
        "Ошибка извлечения %1$@: %2$@", String(describing: archiveName),
        String(describing: message))
    case .trashFailed(let message):
      L10n.tr(
        "Не удалось переместить %1$@ в Корзину: %2$@", String(describing: archiveName),
        String(describing: message))
    }
  }
}

/// Следит за папками из настроек и автоматически извлекает новые архивы.
/// Работает в основном приложении, в том числе в фоновом режиме без окон.
@MainActor
final class WatchedFolderMonitor: ObservableObject {
  static let shared = WatchedFolderMonitor()

  @Published private(set) var events: [WatchedFolderEvent] = []
  @Published private(set) var isExtracting = false

  private let service = ArchiveService()
  private let logger = Logger(subsystem: "app.pangozip.desktop", category: "watched-folders")
  private var watches: [UUID: FolderWatch] = [:]
  private var queue: [WatchedFolderJob] = []
  private var worker: Task<Void, Never>?
  private var isTerminating = false

  var isBusy: Bool { isExtracting || !queue.isEmpty }

  /// Есть ли включённые правила: от этого зависит, остаётся ли приложение в фоне.
  static var isActive: Bool { isActive(rules: WatchedFolderStore.load()) }

  static func isActive(rules: [WatchedFolderRule]) -> Bool {
    rules.contains { $0.isEnabled }
  }

  /// Приводит набор наблюдателей в соответствие с настройками; вызывается при запуске и правках.
  func reload() {
    guard !isTerminating else { return }
    let rules = WatchedFolderStore.load().filter(\.isEnabled)
    for (id, watch) in watches where !rules.contains(where: { $0.id == id }) {
      watch.stop()
      watches[id] = nil
    }
    for rule in rules {
      if let existing = watches[rule.id] {
        if existing.rule == rule { continue }
        existing.stop()
      }
      // Новая или изменённая папка: файлы, которые лежат в ней сейчас, не трогаем.
      let watch = FolderWatch(rule: rule) { [weak self] jobs in self?.enqueue(jobs) }
      watches[rule.id] = watch
      watch.start()
    }
  }

  /// Останавливает слежение, отменяет работу и ждёт очистки временных файлов.
  func prepareTermination() async {
    isTerminating = true
    for watch in watches.values { watch.stop() }
    watches = [:]
    queue.removeAll()
    worker?.cancel()
    await worker?.value
    await service.cleanup()
  }

  private func enqueue(_ jobs: [WatchedFolderJob]) {
    guard !jobs.isEmpty, !isTerminating else { return }
    queue.append(contentsOf: jobs)
    startWorker()
  }

  private func startWorker() {
    guard worker == nil, !queue.isEmpty, !isTerminating else { return }
    worker = Task { [weak self] in
      await self?.drain()
      self?.worker = nil
      // Архив мог появиться, пока очередь уже опустела, а временные файлы ещё убирались.
      self?.startWorker()
    }
  }

  /// Обрабатывает очередь по одному заданию; ошибка одного архива не останавливает остальные.
  private func drain() async {
    isExtracting = true
    defer { isExtracting = false }
    let preferences = ExtractionPreferences.load()
    while !queue.isEmpty, !Task.isCancelled {
      let job = queue.removeFirst()
      let name = job.archive.lastPathComponent
      do {
        let outcome = try await service.extractAndFinish(
          job.archive, directory: job.directory, createsSubfolder: true,
          smartExtraction: preferences.smartExtraction, trashesArchive: job.deletesArchive)
        logger.notice("Watched archive extracted")
        record(.extracted(result: outcome.url.lastPathComponent), name: name)
        if let failure = outcome.trashFailure { record(.trashFailed(message: failure), name: name) }
      } catch ArchiveError.passwordRequired {
        // Модальное окно в фоне неуместно: архив пропускается, запись остаётся в журнале.
        logger.notice("Watched archive skipped: password required")
        record(.needsPassword, name: name)
      } catch is CancellationError {
        break
      } catch {
        logger.error("Watched archive failed: \(error.localizedDescription, privacy: .public)")
        record(.failed(message: error.localizedDescription), name: name)
      }
    }
    await service.cleanup()
  }

  private func record(_ kind: WatchedFolderEvent.Kind, name: String) {
    events.insert(WatchedFolderEvent(date: Date(), archiveName: name, kind: kind), at: 0)
    if events.count > 20 { events.removeLast(events.count - 20) }
  }
}

/// Наблюдение за одной папкой: событие каталога запускает чтение её содержимого, а пока есть
/// файлы в ожидании, чтение повторяется. Папка читается вне главного потока: в «Загрузках»
/// бывают тысячи файлов, и их обход был бы заметен как рывок интерфейса.
@MainActor
final class FolderWatch {
  let rule: WatchedFolderRule
  private let fallbackInterval: TimeInterval
  private let deliver: ([WatchedFolderJob]) -> Void
  /// nil, пока не прочитан исходный список: файлы из него не считаются новыми.
  private var tracker: WatchedFolderTracker?
  private var source: DispatchSourceFileSystemObject?
  private var fallback: Timer?
  private var scan: Task<Void, Never>?
  private var needsRescan = false
  private var followUp: Task<Void, Never>?
  private var isStopped = false

  init(
    rule: WatchedFolderRule, fallbackInterval: TimeInterval = 10,
    deliver: @escaping ([WatchedFolderJob]) -> Void
  ) {
    self.rule = rule
    self.fallbackInterval = fallbackInterval
    self.deliver = deliver
  }

  func start() {
    attachSource()
    requestScan()
    // Страховочный опрос: каталог могли удалить и создать заново, события тогда теряются.
    let timer = Timer.scheduledTimer(withTimeInterval: fallbackInterval, repeats: true) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.source == nil { self.attachSource() }
        self.requestScan()
      }
    }
    timer.tolerance = fallbackInterval / 5
    fallback = timer
  }

  func stop() {
    isStopped = true
    fallback?.invalidate()
    fallback = nil
    followUp?.cancel()
    source?.cancel()
    source = nil
  }

  private func attachSource() {
    source?.cancel()
    source = nil
    let descriptor = open(rule.folderPath, O_EVTONLY)
    guard descriptor >= 0 else { return }
    let watcher = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link], queue: .main)
    watcher.setEventHandler { [weak self, weak watcher] in
      let isGone = watcher.map { !$0.data.isDisjoint(with: [.delete, .rename]) } ?? false
      MainActor.assumeIsolated {
        // Открытый дескриптор следит за прежней папкой: на её место могла встать новая.
        if isGone { self?.attachSource() }
        self?.requestScan()
      }
    }
    watcher.setCancelHandler { close(descriptor) }
    watcher.resume()
    source = watcher
  }

  /// Одновременно идёт одно чтение; события за это время дают ещё одно сразу после него.
  private func requestScan() {
    guard !isStopped else { return }
    guard scan == nil else {
      needsRescan = true
      return
    }
    let folder = rule.folderURL
    scan = Task { [weak self] in
      let files = await Task.detached(priority: .utility) { Self.files(in: folder) }.value
      self?.accept(files)
    }
  }

  private func accept(_ files: [WatchedFileSnapshot]?) {
    scan = nil
    guard !isStopped else { return }
    guard let files else {
      // Недоступная папка (отключённый диск) не равна пустой: иначе после подключения диска
      // все старые архивы показались бы новыми. Ждём страховочного опроса.
      needsRescan = false
      source?.cancel()
      source = nil
      return
    }
    if var tracker {
      let jobs = tracker.update(
        files: files, now: Date(), isOwnOutput: { OwnOutputRegistry.shared.contains($0) })
      self.tracker = tracker
      if !jobs.isEmpty { deliver(jobs) }
    } else {
      tracker = WatchedFolderTracker(
        rule: rule, existingNames: Set(files.map { $0.url.lastPathComponent }))
    }
    if needsRescan {
      needsRescan = false
      requestScan()
    } else if tracker?.hasPending == true {
      scheduleFollowUp()
    }
  }

  /// Файл в ожидании проверяется раз в секунду, пока его размер не перестанет меняться.
  private func scheduleFollowUp() {
    followUp?.cancel()
    followUp = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else { return }
      self?.requestScan()
    }
  }

  /// Читает только обычные файлы верхнего уровня; nil — папка сейчас недоступна.
  private nonisolated static func files(in folder: URL) -> [WatchedFileSnapshot]? {
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard
      let urls = try? FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
    else { return nil }
    return urls.compactMap { url in
      guard let values = try? url.resourceValues(forKeys: Set(keys)),
        values.isRegularFile == true
      else { return nil }
      return WatchedFileSnapshot(
        url: url, size: UInt64(values.fileSize ?? 0),
        modified: values.contentModificationDate ?? .distantPast)
    }
  }
}
