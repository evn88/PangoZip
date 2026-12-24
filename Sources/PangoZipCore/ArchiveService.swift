import Foundation

public actor ArchiveService {
  let executableURL: URL?
  /// Пауза долгих операций этого сервиса: сжатия, проверки и извлечения.
  public nonisolated let pause = EnginePause()
  let workspace = TemporaryWorkspace()
  var sessions: [UUID: SessionState] = [:]
  var busy: Set<UUID> = []
  let previewLimit: UInt64
  let timeout: TimeInterval?
  var generation = 0

  /// Задаёт движок и пределы предпросмотра; рабочая область создаётся при первой операции.
  /// Предела времени по умолчанию нет: большой архив обрабатывается столько, сколько нужно,
  /// а остановить операцию можно отменой задачи. `timeout` оставлен для тестов.
  public init(
    executableURL: URL? = nil, previewLimit: UInt64 = 200 * 1024 * 1024,
    timeout: TimeInterval? = nil
  ) {
    self.executableURL = executableURL ?? Self.resolveEngine()
    self.previewLimit = previewLimit
    self.timeout = timeout
  }

  /// Создаёт сеанс только для обычного файла, неизменившегося за время чтения списка.
  /// Имена старых ZIP перекодируются в приватной копии; `nameEncoding` задаёт кодировку вручную.
  public func open(
    _ url: URL, password: String = "", nameEncoding: ArchiveNameEncoding? = nil
  ) async throws -> ArchiveSession {
    guard url.isFileURL else { throw ArchiveError.invalidArchive }
    // Сначала загружаем из облака: иначе чтение меняет метаданные и отпечаток расходится.
    try await CloudFiles.materializeArchive(url)
    let fingerprint = try FileFingerprint(url)
    guard fingerprint.type == .typeRegular else { throw ArchiveError.invalidArchive }
    let id = UUID()
    let initialGeneration = generation
    let directory = try workspace.sessionDirectory(id)
    do {
      let repaired = try Self.repairNames(of: url, in: directory, preferred: nameEncoding)
      var descriptor = try await readArchive(
        repaired?.url ?? url, password: password, in: directory)
      if repaired != nil {
        // Изменение записало бы в исходный архив имена из копии: такой сеанс только для чтения.
        descriptor.canModify = false
      }
      try Task.checkCancellation()
      guard initialGeneration == generation else { throw ArchiveError.sessionExpired }
      guard try fingerprint == FileFingerprint(url) else { throw ArchiveError.archiveChanged }
      let state = SessionState(
        url: url, source: repaired?.url ?? url, nameEncoding: repaired?.encoding,
        fingerprint: fingerprint, descriptor: descriptor,
        encryption: EncryptionPolicy(
          format: descriptor.format, entries: descriptor.entries, password: password))
      sessions[id] = state
      return snapshot(id: id, state: state)
    } catch {
      try? workspace.removeSession(id)
      throw error
    }
  }

  /// Извлекает только выбранный обычный файл в приватную папку, проверяя размер и quarantine.
  public func materialize(_ entry: ArchiveEntry, in session: ArchiveSession, password: String = "")
    async throws -> URL
  {
    let state = try await checkedState(session)
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    guard state.entries[entry.path] == entry else { throw ArchiveError.sessionExpired }
    guard !entry.isDirectory, !entry.isSymbolicLink else { throw ArchiveError.unsupportedEntry }
    guard entry.size <= previewLimit else { throw ArchiveError.fileTooLarge }
    if let cached = state.cache[entry.path], FileManager.default.fileExists(atPath: cached.path) {
      try Quarantine.copy(from: state.url, to: cached)
      return cached
    }
    try ArchiveListing.validatePath(entry.path)
    let directory = try workspace.sessionDirectory(session.id).appendingPathComponent(
      "preview-" + UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let output = directory.appendingPathComponent(String(entry.path.split(separator: "/").last!))
    do {
      let secret = try EnginePassword.reading(password)
      try await runner().run(
        arguments: ["x", "-so", "-spd", "-ssc", "-y", "-bso0", "-bsp0"] + secret.arguments + [
          "--", state.source.path, entry.path,
        ],
        input: secret.input, outputURL: output, limit: previewLimit)
      try Task.checkCancellation()
      let latest = try await checkedState(session)
      guard latest.digest == state.digest else { throw ArchiveError.archiveChanged }
      let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
      guard (attributes[.size] as? NSNumber)?.uint64Value == entry.size else {
        throw ArchiveError.extractionMismatch
      }
      try Quarantine.copy(from: state.url, to: output)
      sessions[session.id]?.cache[entry.path] = output
      return output
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  /// Удаляет данные сеанса, если для него не зарегистрирована блокирующая операция.
  public func close(_ session: ArchiveSession) throws {
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    try workspace.removeSession(session.id)
    sessions.removeValue(forKey: session.id)
  }

  /// Завершает все сеансы и меняет поколение, чтобы незавершённое открытие не восстановило их.
  public func cleanup() {
    generation += 1
    sessions.removeAll()
    workspace.cleanup()
  }

  /// Строит независимый снимок интерфейса из текущего списка записей.
  func snapshot(id: UUID, state: SessionState) -> ArchiveSession {
    ArchiveSession(
      id: id, url: state.url, contents: state.descriptor.contents,
      format: state.descriptor.format, canModify: state.descriptor.canModify,
      nameEncoding: state.nameEncoding)
  }

  /// Подтверждает принадлежность сеанса и неизменность исходного файла перед продолжением операции.
  func checkedState(_ session: ArchiveSession) async throws -> SessionState {
    guard let state = sessions[session.id], state.url == session.url else {
      throw ArchiveError.sessionExpired
    }
    let validated = try await ArchiveContentDigest.validate(
      state.url, fingerprint: state.fingerprint, digest: state.digest)
    guard var latest = sessions[session.id], latest.url == session.url else {
      throw ArchiveError.sessionExpired
    }
    guard latest.digest == state.digest,
      latest.fingerprint == state.fingerprint || latest.fingerprint == validated,
      try validated == FileFingerprint(state.url)
    else { throw ArchiveError.archiveChanged }
    latest.fingerprint = validated
    sessions[session.id] = latest
    return latest
  }

  /// Проверяет доступность движка перед каждым запуском. Долгие операции запускаются
  /// с пониженным приоритетом, чтобы система и интерфейс оставались отзывчивыми.
  func runner(_ priority: EnginePriority = .interactive) throws -> EngineProcess {
    guard let executableURL, FileManager.default.isExecutableFile(atPath: executableURL.path) else {
      throw ArchiveError.engineUnavailable
    }
    var process = EngineProcess(executableURL: executableURL, timeout: timeout, priority: priority)
    // Пауза касается только долгих операций; список архива и предпросмотр не ждут.
    if priority == .background { process.pause = pause }
    return process
  }

  /// Точные имена для движка: `-i` — с чем работать, `-x` — что пропустить. Они передаются
  /// файлом-списком, но движок делит его строки и по CR, поэтому имена с управляющими символами
  /// («Icon\r» у папок со своим значком) идут отдельными аргументами.
  static func nameArguments(_ flag: String, _ names: [String], list: URL) throws -> [String] {
    var listed: [String] = []
    var arguments: [String] = []
    var argumentBytes = 0
    for name in names {
      if name.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
        arguments.append(flag + "!" + name)
        argumentBytes += name.utf8.count + 4
      } else {
        listed.append(name)
      }
    }
    // Длина командной строки ограничена системой.
    guard argumentBytes <= 128 * 1024 else { throw ArchiveError.unsafePath }
    guard !listed.isEmpty else { return arguments }
    // 7zz обрезает пробелы по краям строк списка, поэтому каждое имя берётся в кавычки:
    // движок снимает только внешнюю пару, сохраняя пробелы и внутренние кавычки имени.
    let lines = listed.map { "\"" + $0 + "\"\n" }.joined()
    try Data(lines.utf8).write(to: list)
    return [flag + "@" + list.path] + arguments
  }

  /// Предпочитает движок комплекта приложения, затем ищет локальную разработческую установку.
  static func resolveEngine() -> URL? {
    let candidates = [
      Bundle.main.resourceURL?.appendingPathComponent("Engine/7zz"),
      URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
        "Resources/Engine/7zz"),
      URL(fileURLWithPath: "/opt/homebrew/bin/7zz"), URL(fileURLWithPath: "/usr/local/bin/7zz"),
    ]
    return candidates.compactMap { $0 }.first {
      FileManager.default.isExecutableFile(atPath: $0.path)
    }
  }
}
