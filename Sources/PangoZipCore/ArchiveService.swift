import Darwin
import Foundation

public actor ArchiveService {
  private struct Descriptor: Sendable {
    let format: String
    var canModify: Bool
    let isMultipart: Bool
    let volumeCount: Int
    let contents: ArchiveContents
    var entries: [ArchiveEntry] { contents.entries }
  }

  private struct EncryptionPolicy: Sendable {
    let enabled: Bool
    let zipMethod: String
    /// Сохраняет признак шифрования и метод ZIP, чтобы изменение не ослабляло защиту архива.
    init(format: String, entries: [ArchiveEntry], password: String) {
      enabled = entries.contains(where: \.isEncrypted) || (format == "7z" && !password.isEmpty)
      let methods = entries.filter(\.isEncrypted).compactMap(\.method).joined(separator: " ")
      zipMethod =
        methods.contains("AES-256")
        ? "AES256"
        : methods.contains("AES-192")
          ? "AES192" : methods.contains("AES-128") ? "AES128" : "ZipCrypto"
    }
  }

  private struct UndoState: Sendable {
    let url: URL
    let fingerprint: FileFingerprint
    let digest: Data
    let descriptor: Descriptor
  }

  private struct SessionState: Sendable {
    let url: URL
    /// Файл, который читает движок: сам архив либо его копия с именами в UTF-8.
    let source: URL
    let nameEncoding: ArchiveNameEncoding?
    var fingerprint: FileFingerprint
    var digest: Data?
    var descriptor: Descriptor
    let encryption: EncryptionPolicy
    var entries: [String: ArchiveEntry] { descriptor.contents.index }
    var cache: [String: URL] = [:]
    var edits: [UUID: ArchiveEdit] = [:]
    var undo: UndoState?
  }

  private enum Mutation: Sendable {
    case add([URL], String, Bool)
    case delete([String])
    case save([ArchiveEdit])
  }

  private let executableURL: URL?
  /// Пауза долгих операций этого сервиса: сжатия, проверки и извлечения.
  public nonisolated let pause = EnginePause()
  private let workspace = TemporaryWorkspace()
  private var sessions: [UUID: SessionState] = [:]
  private var busy: Set<UUID> = []
  private let previewLimit: UInt64
  private let timeout: TimeInterval?
  private var generation = 0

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

  /// Возвращает существующую правку или создаёт отдельную рабочую копию для внешнего редактора.
  public func beginEditing(_ entry: ArchiveEntry, in session: ArchiveSession, password: String = "")
    async throws -> ArchiveEdit
  {
    let state = try await checkedState(session)
    guard state.descriptor.canModify else { throw ArchiveError.readOnlyArchive }
    if let existing = state.edits.values.first(where: { $0.entry.path == entry.path }) {
      return existing
    }
    let source = try await materialize(entry, in: session, password: password)
    let directory = try workspace.sessionDirectory(session.id).appendingPathComponent(
      "edit-" + UUID().uuidString)
    let destination = directory.appendingPathComponent(
      String(entry.path.split(separator: "/").last!))
    do {
      try await StagedFiles.copy(source, to: destination)
      let latest = try await checkedState(session)
      // mutate сохраняет снимок состояния; новую правку нельзя регистрировать до его завершения.
      guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
      guard latest.entries[entry.path] == entry else { throw ArchiveError.archiveChanged }
      if let existing = latest.edits.values.first(where: { $0.entry.path == entry.path }) {
        try? FileManager.default.removeItem(at: directory)
        return existing
      }
      let edit = ArchiveEdit(sessionID: session.id, entry: entry, fileURL: destination)
      sessions[session.id]?.edits[edit.id] = edit
      return edit
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  /// Добавляет подготовленные копии в выбранную папку через проверяемую транзакцию.
  public func add(
    _ urls: [URL], to session: ArchiveSession, directory: String = "", password: String = "",
    excludingSystemFiles: Bool = true
  ) async throws -> ArchiveSession {
    try await CloudFiles.materialize(urls)
    return try await mutate(
      .add(urls, directory, excludingSystemFiles), session: session, password: password)
  }

  /// Удаляет выбранные записи вместе с потомками; затронутые активные правки блокируют операцию.
  public func delete(_ paths: [String], from session: ArchiveSession, password: String = "")
    async throws -> ArchiveSession
  {
    try await mutate(.delete(paths), session: session, password: password)
  }

  /// Сохраняет только зарегистрированные рабочие копии, которые не изменились за время транзакции.
  public func save(
    _ edits: [ArchiveEdit], in session: ArchiveSession, password: String = "",
    retainingWorkingCopies: Bool = false
  )
    async throws -> ArchiveSession
  {
    try await mutate(
      .save(edits), session: session, password: password,
      retainingWorkingCopies: retainingWorkingCopies)
  }

  /// История доступна один раз, когда внешние редакторы больше не могут сохранить старую копию.
  public func canUndo(_ session: ArchiveSession) async throws -> Bool {
    let state = try await checkedState(session)
    return state.undo != nil && state.edits.isEmpty && !busy.contains(session.id)
  }

  /// Восстанавливает последний снимок только поверх неизменившегося архива и проверяет целостность.
  public func undoLastChange(in session: ArchiveSession, password: String = "") async throws
    -> ArchiveSession
  {
    let state = try await checkedState(session)
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    guard state.edits.isEmpty else { throw ArchiveError.activeEdits }
    guard let undo = state.undo else { throw ArchiveError.invalidOperation }
    // Флаг занятости ставится до первой приостановки, иначе параллельная мутация успеет начаться.
    busy.insert(session.id)
    defer { busy.remove(session.id) }
    _ = try await ArchiveContentDigest.validate(
      undo.url, fingerprint: undo.fingerprint, digest: undo.digest)
    let transaction = try workspace.transactionDirectory(nextTo: state.url)
    defer { try? workspace.removeTransaction(transaction) }
    let working = transaction.appendingPathComponent("restore." + undo.descriptor.format)
    try await Self.duplicateArchive(undo.url, to: working)
    try await verify(working, password: .reading(password), in: transaction)
    let descriptor = try await readArchive(working, password: password, in: transaction)
    guard descriptor.entries == undo.descriptor.entries else {
      throw ArchiveError.extractionMismatch
    }
    try Task.checkCancellation()
    let validated = try await checkedState(session)
    try replaceOriginal(validated, with: working)
    var updated = state
    updated.fingerprint = try FileFingerprint(state.url)
    updated.digest = undo.digest
    updated.descriptor = undo.descriptor
    updated.cache.removeAll()
    updated.undo = nil
    sessions[session.id] = updated
    try? FileManager.default.removeItem(at: undo.url)
    return snapshot(id: session.id, state: updated)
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

  /// Собирает обновлённый архив рядом с оригиналом, проверяет его и только затем согласованно
  /// заменяет оригинал. До замены оригинал лишь читается.
  private func mutate(
    _ mutation: Mutation, session: ArchiveSession, password: String,
    retainingWorkingCopies: Bool = false
  ) async throws
    -> ArchiveSession
  {
    let state = try await checkedState(session)
    guard state.descriptor.canModify else { throw ArchiveError.readOnlyArchive }
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    let encrypted = state.encryption.enabled
    guard !encrypted || !password.isEmpty else { throw ArchiveError.passwordRequired }
    busy.insert(session.id)
    defer { busy.remove(session.id) }
    let manager = FileManager.default
    let transaction = try workspace.transactionDirectory(nextTo: state.url)
    defer { try? workspace.removeTransaction(transaction) }
    let working = transaction.appendingPathComponent("working." + state.descriptor.format)
    let inputs = transaction.appendingPathComponent("inputs")
    try manager.createDirectory(
      at: inputs, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let usesPassword = encrypted || (state.descriptor.format == "7z" && !password.isEmpty)
    let writePassword = usesPassword ? try EnginePassword.writing(password) : .none
    let readPassword = usesPassword ? try EnginePassword.reading(password) : .none
    // Неверный пароль обнаружится до долгого сжатия. Весь архив с ним проверяется после записи.
    let probe = state.descriptor.entries.lazy.filter { $0.isEncrypted && $0.size > 0 }
      .min { $0.size < $1.size }
    if let probe {
      try await verify(state.url, only: probe.path, password: readPassword, in: transaction)
    }
    var names: [String] = []
    var removed: Set<String> = []
    var savedEdits: [ArchiveEdit] = []
    var editFingerprints: [UUID: FileFingerprint] = [:]
    var command = "a"
    switch mutation {
    case .add(let urls, let destination, let skipsSystemFiles):
      guard !urls.isEmpty else { throw ArchiveError.invalidOperation }
      if !destination.isEmpty {
        try ArchiveListing.validatePath(destination)
        guard
          state.entries[destination]?.isDirectory == true
            || state.entries.keys.contains(where: { $0.hasPrefix(destination + "/") })
        else { throw ArchiveError.invalidOperation }
      }
      for url in urls {
        guard url.isFileURL else { throw ArchiveError.invalidOperation }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let archivePath = state.url.resolvingSymlinksInPath().standardizedFileURL.path
        let type = try FileFingerprint(url).type
        guard path != archivePath, !(type == .typeDirectory && archivePath.hasPrefix(path + "/"))
        else { throw ArchiveError.invalidOperation }
        if skipsSystemFiles, SystemFiles.isSystemName(url.lastPathComponent) { continue }
        let name =
          destination.isEmpty ? url.lastPathComponent : destination + "/" + url.lastPathComponent
        try ArchiveListing.validatePath(name)
        guard
          !state.edits.values.contains(where: {
            $0.entry.path == name || $0.entry.path.hasPrefix(name + "/")
          })
        else { throw ArchiveError.activeEdits }
        try await StagedFiles.copy(
          url, to: inputs.appendingPathComponent(name), skippingSystemFiles: skipsSystemFiles,
          cloning: true)
        names.append(name)
      }
      guard !names.isEmpty else { throw ArchiveError.invalidOperation }
    case .delete(let paths):
      let selection = PathSubtrees(
        try ArchiveSelection.topLevelPaths(paths, entries: state.descriptor.entries))
      removed = Set(state.entries.keys.filter(selection.contains))
      guard !state.edits.values.contains(where: { removed.contains($0.entry.path) }) else {
        throw ArchiveError.activeEdits
      }
      names = removed.sorted()
      command = "d"
    case .save(let edits):
      guard !edits.isEmpty, Set(edits.map(\.id)).count == edits.count else {
        throw ArchiveError.invalidOperation
      }
      for edit in edits {
        guard edit.sessionID == session.id, state.edits[edit.id] == edit,
          state.entries[edit.entry.path] != nil
        else { throw ArchiveError.archiveChanged }
        let signature = try FileFingerprint(edit.fileURL)
        guard signature.type == .typeRegular else { throw ArchiveError.unsupportedEntry }
        editFingerprints[edit.id] = signature
        let target = inputs.appendingPathComponent(edit.entry.path)
        try await StagedFiles.copy(edit.fileURL, to: target)
        if let mode = edit.entry.permissions, let permissions = Self.permissions(from: mode) {
          try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
        }
        names.append(edit.entry.path)
      }
      savedEdits = edits
    }
    let list = transaction.appendingPathComponent("items.list")
    try Self.writeNameList(names, to: list)
    var arguments =
      [
        // «-sae» оставляет имя архива как есть: без него к имени без расширения добавилось бы «.zip».
        command, "-t" + state.descriptor.format, "-sae", "-spd", "-ssc", "-snl", "-y", "-scsUTF-8",
        "-bsp0",
        "-i@" + list.path,
      ] + writePassword.arguments
    if encrypted && state.descriptor.format == "7z" { arguments.append("-mhe=on") }
    if encrypted && state.descriptor.format == "zip" {
      arguments.append("-mem=" + state.encryption.zipMethod)
    }
    // «-u-» запрещает менять исходный архив, «-u!» пишет обновлённый в отдельный файл. Движок и так
    // создаёт архив заново, поэтому рабочая копия оригинала была бы лишней.
    arguments += ["-u-", "-u!" + working.path, "--", state.url.path]
    let undoURL = try workspace.sessionDirectory(session.id).appendingPathComponent(
      "undo-" + UUID().uuidString + "." + state.descriptor.format)
    var retainedUndo = false
    defer { if !retainedUndo { try? manager.removeItem(at: undoURL) } }
    try await Self.duplicateArchive(state.url, to: undoURL)
    // Суммы считаются, пока движок занят своими данными: ждать их отдельно не приходится.
    async let undoDigest = Self.digest(of: undoURL, known: state.digest)
    try await runner(.background).run(
      arguments: arguments, input: writePassword.input,
      outputURL: transaction.appendingPathComponent("mutation.log"),
      limit: 32 * 1024 * 1024, workingDirectory: inputs)
    async let workingDigest = ArchiveContentDigest.hash(working)
    try await verify(working, password: readPassword, in: transaction)
    let descriptor = try await readArchive(working, password: password, in: transaction)
    let newEntries = descriptor.contents.index
    guard descriptor.format == state.descriptor.format,
      removed.allSatisfy({ newEntries[$0] == nil })
    else { throw ArchiveError.extractionMismatch }
    if command == "a" {
      guard names.allSatisfy({ newEntries[$0] != nil }) else {
        throw ArchiveError.extractionMismatch
      }
    }
    // Всё, что не меняли, должно остаться прежним.
    let changed = PathSubtrees(names)
    for (path, entry) in state.entries where !entry.isDirectory && !changed.contains(path) {
      guard let current = newEntries[path], current.size == entry.size,
        current.checksum == entry.checksum, current.isEncrypted == entry.isEncrypted
      else { throw ArchiveError.extractionMismatch }
    }
    try Task.checkCancellation()
    _ = try await checkedState(session)
    let undo = UndoState(
      url: undoURL, fingerprint: try FileFingerprint(undoURL), digest: try await undoDigest,
      descriptor: state.descriptor)
    let digest = try await workingDigest
    try Task.checkCancellation()
    let validated = try await checkedState(session)
    try replaceOriginal(validated, with: working, editFingerprints: editFingerprints)
    var updated = state
    updated.fingerprint = try FileFingerprint(state.url)
    updated.digest = digest
    updated.descriptor = descriptor
    updated.cache.removeAll()
    updated.undo = undo
    for edit in savedEdits where !retainingWorkingCopies {
      try? manager.removeItem(at: edit.fileURL.deletingLastPathComponent())
      updated.edits.removeValue(forKey: edit.id)
    }
    sessions[session.id] = updated
    retainedUndo = true
    if let previous = state.undo { try? manager.removeItem(at: previous.url) }
    return snapshot(id: session.id, state: updated)
  }

  /// Точные пути служебных файлов передаются движку списком исключений. Список делит строки
  /// и по CR, поэтому имена с управляющими символами («Icon\r» у папок со своим значком)
  /// идут отдельными аргументами.
  static func exclusionArguments(_ paths: [String], in directory: URL) throws -> [String] {
    var listed: [String] = []
    var arguments: [String] = []
    var argumentBytes = 0
    for path in paths {
      if path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
        arguments.append("-x!" + path)
        argumentBytes += path.utf8.count + 4
      } else {
        listed.append(path)
      }
    }
    // Длина командной строки ограничена системой.
    guard argumentBytes <= 128 * 1024 else { throw ArchiveError.unsafePath }
    if !listed.isEmpty {
      let list = directory.appendingPathComponent("exclude.list")
      try writeNameList(listed, to: list)
      arguments.append("-x@" + list.path)
    }
    return arguments
  }

  /// 7zz обрезает пробелы по краям строк list-файла, поэтому каждое имя берётся в кавычки:
  /// движок снимает только внешнюю пару, сохраняя пробелы и внутренние кавычки имени.
  static func writeNameList(_ names: [String], to url: URL) throws {
    try Data((names.map { "\"" + $0 + "\"" }.joined(separator: "\n") + "\n").utf8).write(to: url)
  }

  /// Согласованная замена сравнивает fingerprint непосредственно перед атомарной публикацией.
  private func replaceOriginal(
    _ state: SessionState, with working: URL, editFingerprints: [UUID: FileFingerprint] = [:]
  ) throws {
    var coordinationError: NSError?
    var replacementError: Error?
    NSFileCoordinator().coordinate(
      writingItemAt: state.url, options: .forReplacing, error: &coordinationError
    ) { url in
      do {
        guard try state.fingerprint == FileFingerprint(url) else {
          throw ArchiveError.archiveChanged
        }
        for (id, fingerprint) in editFingerprints {
          guard let edit = state.edits[id], try fingerprint == FileFingerprint(edit.fileURL) else {
            throw ArchiveError.editedFileChanged
          }
        }
        // 7zz пересоздаёт рабочую копию без расширенных атрибутов оригинала.
        try Quarantine.copy(from: url, to: working)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: working)
      } catch { replacementError = error }
    }
    if let coordinationError { throw coordinationError }
    if let replacementError { throw replacementError }
  }

  /// Готовая сумма подходит, пока файл не менялся: копия создана из уже проверенного архива.
  private static func digest(of url: URL, known: Data?) async throws -> Data {
    if let known { return known }
    return try await ArchiveContentDigest.hash(url)
  }

  /// Делает независимый экземпляр архива: клон APFS, а где он невозможен — полную копию.
  private static func duplicateArchive(_ source: URL, to destination: URL) async throws {
    try await BlockingWork.run {
      let before = try FileFingerprint(source)
      guard before.type == .typeRegular else { throw ArchiveError.invalidArchive }
      if StagedFiles.clone(source, to: destination) {
        guard try before == FileFingerprint(source) else { throw ArchiveError.archiveChanged }
        return
      }
      let input = try FileBlocks.openForReading(source)
      defer { Darwin.close(input) }
      let output = try FileBlocks.create(destination)
      defer { Darwin.close(output) }
      try FileBlocks.read(input) { try FileBlocks.write($0, to: output) }
      // COPYFILE_METADATA сохраняет quarantine, остальные xattr и ACL, не клонируя данные.
      guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      try Task.checkCancellation()
      guard try before == FileFingerprint(source),
        try FileFingerprint(destination).type == .typeRegular
      else { throw ArchiveError.archiveChanged }
    }
  }

  /// Проверяет целостность движком и удаляет временный журнал независимо от результата.
  /// `path` ограничивает проверку одной записью.
  private func verify(
    _ url: URL, only path: String? = nil, password: EnginePassword, in directory: URL,
    progress: (@Sendable (EngineProgressUpdate) async -> Void)? = nil
  ) async throws {
    let output = directory.appendingPathComponent(UUID().uuidString + ".verify")
    defer { try? FileManager.default.removeItem(at: output) }
    try await runner(.background).run(
      arguments: ["t", "-spd", "-ssc", progress == nil ? "-bsp0" : "-bsp2"] + password.arguments
        + ["--", url.path] + (path.map { [$0] } ?? []),
      input: password.input, outputURL: output,
      limit: 32 * 1024 * 1024, progress: progress)
  }

  /// Список на миллион файлов занимает около полугигабайта.
  private static let listingLimit: UInt64 = 1024 * 1024 * 1024

  /// Форматы одного сжатого потока без списка файлов.
  private static let streamFormats: Set<String> = ["xz", "bzip2", "zstd", "lzma"]

  /// xz, bzip2, zstd и lzma не хранят имя файла: 7zz выводит его из имени архива, список — нет.
  static func namedStreamListing(_ body: String, format: String, url: URL) -> String {
    guard streamFormats.contains(format),
      !body.hasPrefix("Path = "), !body.contains("\nPath = ")
    else { return body }
    let stem = url.deletingPathExtension().lastPathComponent
    let isShortTar = ["txz", "tbz", "tbz2", "tzst", "tlz"].contains(url.pathExtension.lowercased())
    let name = stem.isEmpty ? url.lastPathComponent : stem + (isShortTar ? ".tar" : "")
    return "Path = " + name + "\n" + body
  }

  /// Однофайловый поток без поля размера нельзя проверить при извлечении, пока размер не известен.
  static func hasUnknownStreamSize(_ body: String, format: String) -> Bool {
    streamFormats.contains(format)
      && (body.hasPrefix("Size = \n") || body.contains("\nSize = \n"))
  }

  /// Берёт итоговый распакованный размер из отчёта `7zz t` (строка «Size: N» после проверки).
  static func testedStreamSize(_ report: String) -> UInt64? {
    report.components(separatedBy: "\n").last { $0.hasPrefix("Size:") }
      .flatMap { UInt64($0.dropFirst(5).trimmingCharacters(in: .whitespaces)) }
  }

  /// Для ZIP с именами в старой кодировке пишет в папку сеанса копию с именами в UTF-8.
  /// nil — исправлять нечего либо архив устроен сложнее, чем умеет `ZipNameRepair`.
  private static func repairNames(
    of url: URL, in directory: URL, preferred: ArchiveNameEncoding?
  ) throws -> (url: URL, encoding: ArchiveNameEncoding)? {
    guard let names = ZipNameRepair.legacyNames(in: url),
      let encoding = preferred ?? ArchiveNameEncoding.detect(names)
    else { return nil }
    let copy = directory.appendingPathComponent("names-" + UUID().uuidString + ".zip")
    do {
      try ZipNameRepair.rewrite(url, to: copy, using: encoding)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Имена не укладываются в выбранную кодировку: архив открывается как есть.
      try? FileManager.default.removeItem(at: copy)
      return nil
    }
    return (copy, encoding)
  }

  /// Читает список архива. Разбор больших списков идёт вне исполнителя actor.
  private func readArchive(_ url: URL, password: String, in directory: URL) async throws
    -> Descriptor
  {
    let listing = directory.appendingPathComponent(UUID().uuidString + ".listing")
    defer { try? FileManager.default.removeItem(at: listing) }
    let secret = try EnginePassword.reading(password)
    try await runner().run(
      // «-spd» нужен и здесь: имя архива «a*.zip» иначе стало бы маской для соседних файлов.
      arguments: ["l", "-slt", "-spd", "-sccUTF-8"] + secret.arguments + ["--", url.path],
      input: secret.input, outputURL: listing, limit: Self.listingLimit)
    let document = try ListingDocument(contentsOf: listing)
    var body = document.body
    if Self.streamFormats.contains(document.format) {
      var text = Self.namedStreamListing(
        String(decoding: body, as: UTF8.self), format: document.format, url: url)
      if Self.hasUnknownStreamSize(text, format: document.format) {
        let size = try await measureStream(url, password: secret, in: directory)
        text = text.components(separatedBy: "\n")
          .map { $0 == "Size = " ? "Size = \(size)" : $0 }.joined(separator: "\n")
      }
      body = Data(text.utf8)
    }
    let contents = try await BlockingWork.run { [body] in try ArchiveContents(listing: body) }
    return Descriptor(
      format: document.format,
      canModify: ["zip", "7z", "tar"].contains(document.format) && !document.isMultipart
        && !document.hasStub,
      isMultipart: document.isMultipart, volumeCount: document.volumeCount, contents: contents)
  }

  /// bzip2 и zstd часто не хранят исходный размер: 7zz узнаёт его только полной проверкой потока.
  private func measureStream(_ url: URL, password: EnginePassword, in directory: URL) async throws
    -> UInt64
  {
    let output = directory.appendingPathComponent(UUID().uuidString + ".test")
    defer { try? FileManager.default.removeItem(at: output) }
    try await runner().run(
      arguments: ["t", "-spd", "-bsp0", "-bso1", "-sccUTF-8"] + password.arguments + [
        "--", url.path,
      ],
      input: password.input, outputURL: output, limit: 1024 * 1024)
    guard let report = String(data: try Data(contentsOf: output), encoding: .utf8),
      let size = Self.testedStreamSize(report)
    else { throw ArchiveError.malformedListing }
    return size
  }

  /// Строит независимый снимок интерфейса из текущего списка записей.
  private func snapshot(id: UUID, state: SessionState) -> ArchiveSession {
    ArchiveSession(
      id: id, url: state.url, entries: state.descriptor.entries,
      roots: state.descriptor.contents.roots,
      format: state.descriptor.format, canModify: state.descriptor.canModify,
      nameEncoding: state.nameEncoding)
  }

  /// Подтверждает принадлежность сеанса и неизменность исходного файла перед продолжением операции.
  private func checkedState(_ session: ArchiveSession) async throws -> SessionState {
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
  private func runner(_ priority: EnginePriority = .interactive) throws -> EngineProcess {
    guard let executableURL, FileManager.default.isExecutableFile(atPath: executableURL.path) else {
      throw ArchiveError.engineUnavailable
    }
    var process = EngineProcess(executableURL: executableURL, timeout: timeout, priority: priority)
    // Пауза касается только долгих операций; список архива и предпросмотр не ждут.
    if priority == .background { process.pause = pause }
    return process
  }

  /// Переводит обычные Unix-права из текстового режима, не восстанавливая специальные биты.
  private static func permissions(from mode: String) -> Int? {
    guard mode.count >= 10 else { return nil }
    var value = 0
    for (index, char) in mode.dropFirst().prefix(9).enumerated() {
      let readable = index % 3 == 0 && char == "r"
      let writable = index % 3 == 1 && char == "w"
      let executable = index % 3 == 2 && ["x", "s", "t"].contains(char)
      if readable || writable || executable { value |= 1 << (8 - index) }
    }
    return value
  }

  /// Предпочитает движок комплекта приложения, затем ищет локальную разработческую установку.
  private static func resolveEngine() -> URL? {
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

extension ArchiveService {
  /// Копирует выбранные объекты, проверяет созданный архив и публикует его под свободным именем.
  public func createArchive(
    from urls: [URL], proposedURL: URL, format: String, options: CompressionOptions? = nil,
    password: String = "", progress observer: ArchiveProgressHandler? = nil
  ) async throws -> URL {
    // Тот же прогресс публикуется для пустого файла под именем будущего архива: Finder рисует
    // рядом с ним круговой индикатор. Поэтому строка прогресса движка нужна всегда.
    let finder = FinderFileProgress()
    defer { finder.finish() }
    let progress: ArchiveProgressHandler? = { update in
      finder.update(update)
      await observer?(update)
    }
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    guard CompressionOptions.supportedFormats.contains(format), !urls.isEmpty,
      proposedURL.isFileURL
    else { throw ArchiveError.invalidOperation }
    // tar, tar.gz, tar.xz и wim не шифруют: молча создать открытый архив вместо защищённого нельзя.
    guard password.isEmpty || CompressionOptions.supportsPassword(format) else {
      throw ArchiveError.invalidOperation
    }
    try await CloudFiles.materialize(urls, progress: progress)
    let compression = options ?? CompressionOptions(format: format)
    let initialGeneration = generation
    let transaction = try workspace.transactionDirectory(nextTo: proposedURL)
    defer { try? workspace.removeTransaction(transaction) }
    var sources: [ArchiveSource] = []
    var names: Set<String> = []
    var seen: Set<URL> = []
    let selected = Set(urls.map { $0.standardizedFileURL.path })
    for url in urls {
      guard url.isFileURL else { throw ArchiveError.invalidOperation }
      let path = url.standardizedFileURL
      guard seen.insert(path).inserted else { continue }
      // Если выбрана и папка, и её содержимое, сохраняем содержимое только внутри папки.
      let isNested = path.path.enclosingFolders.contains { folder in
        let folder = String(folder)
        return selected.contains(folder)
          && (try? FileFingerprint(URL(fileURLWithPath: folder)).type) == .typeDirectory
      }
      if isNested { continue }
      // Рабочая папка внутри исходной попала бы в собственный архив.
      let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
      guard !transaction.resolvingSymlinksInPath().path.hasPrefix(resolved + "/") else {
        throw ArchiveError.invalidOperation
      }
      if compression.excludesSystemFiles, SystemFiles.isSystemName(url.lastPathComponent) {
        continue
      }
      try ArchiveListing.validatePath(url.lastPathComponent)
      // Объекты из разных папок с одинаковым именем заняли бы одно место в корне архива.
      guard names.insert(url.lastPathComponent).inserted else { throw ArchiveError.duplicatePath }
      sources.append(ArchiveSource(url: path, name: url.lastPathComponent))
    }
    guard !sources.isEmpty else { throw ArchiveError.invalidOperation }
    // Движок читает файлы прямо с их места: копия во временную папку удвоила бы запись на диск
    // и отложила бы начало сжатия на всё время копирования. Обход смотрит только метаданные.
    // Явный тип замыкания: в тернарном операторе компилятор не выводит асинхронный тип.
    var counting: (@Sendable (Int) async -> Void)?
    if progress != nil {
      counting = { count in await reporter.report(phase: .preparing, totalFiles: count) }
    }
    let scan = try await ArchiveSourceScan.scan(
      sources, skippingSystemFiles: compression.excludesSystemFiles, progress: counting)
    let bytes = scan.bytes
    let files = scan.files
    let list = transaction.appendingPathComponent("items.list")
    try Self.writeNameList(sources.map(\.url.path), to: list)
    let exclusions = try Self.exclusionArguments(scan.excluded, in: transaction)
    let settings = CompressionOptions(
      format: format, level: compression.level, solid: compression.solid,
      threads: compression.threads, volumeSizeMB: compression.volumeSizeMB,
      encryptsFileNames: compression.encryptsFileNames)
    let isCompressedTar = format == "tar.gz" || format == "tar.xz"
    let working = transaction.appendingPathComponent("working." + format)
    // Многотомный результат: 7zz добавляет к имени .001, .002 и так далее.
    let firstVolume = URL(fileURLWithPath: working.path + ".001")
    let measured = settings.volumeSizeMB == nil ? working : firstVolume
    let target =
      finder.reserve(
        proposed: proposedURL, format: format, volumes: settings.volumeSizeMB != nil,
        sources: sources.map(\.url)) ?? proposedURL
    await reporter.report(
      phase: .compressing, fraction: 0, processedBytes: 0, totalBytes: bytes, totalFiles: files)
    let secret = try EnginePassword.writing(password)
    // -r- отключает рекурсивный поиск по имени: без него объект с «*» или «?» в имени искался бы
    // во всех вложенных папках своего родителя. Содержимое выбранных папок добавляется целиком.
    let selection =
      ["-spd", "-ssc", "-snl", "-r-", "-scsUTF-8", "-i@" + list.path] + exclusions
    let engineProgress = reporter.engine(
      phase: .compressing, from: 0, to: 0.9, totalBytes: bytes, totalFiles: files,
      outputURL: measured)
    let log = transaction.appendingPathComponent("create.log")
    do {
      if isCompressedTar {
        // TAR сразу передаётся сжимающему процессу через канал: промежуточный файл размером
        // со все исходные данные не создаётся. Имя внутри потока берётся из имени архива.
        let innerName = ArchiveOutput.stem(of: proposedURL, removing: "." + format) + ".tar"
        try await runner(.background).run(
          stages: [
            EngineStage(
              arguments: ["a", "-ttar", "-so", "-bso0", progress == nil ? "-bsp0" : "-bsp2"]
                + selection + ["--", transaction.appendingPathComponent("stream.tar").path],
              workingDirectory: transaction),
            EngineStage(
              arguments: [
                "a", "-t" + (format == "tar.gz" ? "gzip" : "xz"), "-si" + innerName, "-bsp0",
              ] + settings.arguments + ["--", working.path],
              workingDirectory: transaction),
          ], outputURL: log, limit: 32 * 1024 * 1024, progress: engineProgress)
      } else {
        var arguments = ["a", "-t" + format, progress == nil ? "-bsp0" : "-bsp2"]
        arguments += selection + settings.arguments + settings.volumeArguments
        if !password.isEmpty {
          let hidesNames = settings.encryptsFileNames ? "-mhe=on" : "-mhe=off"
          arguments += secret.arguments + [format == "7z" ? hidesNames : "-mem=AES256"]
        }
        arguments += ["--", working.path]
        try await runner(.background).run(
          arguments: arguments,
          input: secret.input, outputURL: log, limit: 32 * 1024 * 1024,
          workingDirectory: transaction, progress: engineProgress)
      }
    } catch let error as ArchiveError where error == .invalidArchive {
      // Движок завершился с ошибкой: чаще всего файл удалили или изменили прямо во время чтения.
      try Task.checkCancellation()
      let latest = try? await ArchiveSourceScan.scan(
        sources, skippingSystemFiles: compression.excludesSystemFiles)
      throw latest?.signature == scan.signature ? error : ArchiveError.sourceChanged
    }
    // Архив должен соответствовать одному состоянию файлов, а не смеси старого и нового.
    let latest = try await ArchiveSourceScan.scan(
      sources, skippingSystemFiles: compression.excludesSystemFiles)
    guard latest.signature == scan.signature else { throw ArchiveError.sourceChanged }
    // Тома находятся по числовому суффиксу; верификация и чтение идут по первому тому.
    var volumes: [URL] = []
    if settings.volumeSizeMB != nil {
      let prefix = working.lastPathComponent + "."
      volumes = try FileManager.default.contentsOfDirectory(
        at: transaction, includingPropertiesForKeys: nil
      ).filter {
        let tail = $0.lastPathComponent.dropFirst(prefix.count)
        return $0.lastPathComponent.hasPrefix(prefix) && !tail.isEmpty
          && tail.allSatisfy { $0.isASCII && $0.isNumber }
      }.sorted { $0.lastPathComponent < $1.lastPathComponent }
      guard volumes.first?.lastPathComponent == firstVolume.lastPathComponent else {
        throw ArchiveError.invalidArchive
      }
    }
    let primary = volumes.first ?? working
    await reporter.report(
      phase: .verifying, fraction: 0.9, processedBytes: 0, totalBytes: bytes,
      totalFiles: files, outputURL: primary)
    try await verify(
      primary, password: password.isEmpty ? .none : .reading(password), in: transaction,
      progress: reporter.engine(
        phase: .verifying, from: 0.9, to: 0.99, totalBytes: bytes, totalFiles: files,
        outputURL: primary))
    // Список не разбирается: проверка уже прочитала и оглавление, и данные, а имена проверил обход.
    try Task.checkCancellation()
    guard initialGeneration == generation else { throw ArchiveError.sessionExpired }
    await reporter.report(
      phase: .finalizing, fraction: 0.99, processedBytes: bytes, totalBytes: bytes,
      completedFiles: files, totalFiles: files, outputURL: primary)
    try Task.checkCancellation()
    guard initialGeneration == generation else { throw ArchiveError.sessionExpired }
    // Место пустого файла освобождается прямо перед переносом: архив занимает то же имя.
    finder.finish()
    let result: URL
    if !volumes.isEmpty || isCompressedTar {
      // Составные расширения и наборы томов публикуются под общим свободным именем.
      let stem = ArchiveOutput.stem(of: target, removing: "." + format)
      let prefix = "working"
      let items =
        volumes.isEmpty
        ? [(source: working, suffix: "." + format)]
        : volumes.map { (source: $0, suffix: String($0.lastPathComponent.dropFirst(prefix.count))) }
      result = try ArchiveOutput.publishSet(
        items, parent: target.deletingLastPathComponent(), stem: stem)[0]
    } else {
      result = try ArchiveOutput.publish(working, proposed: target, isDirectory: false)
    }
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: bytes, totalBytes: bytes,
      completedFiles: files, totalFiles: files, outputURL: result)
    return result
  }

  /// Проверяет пути, ссылки и суммарный размер; готовые объекты публикует без перезаписи.
  /// С `smartExtraction` единственный объект в корне архива публикуется без обёрточной папки;
  /// возвращается фактически опубликованный объект.
  public func extractArchive(
    _ url: URL, password: String = "", maximumBytes: UInt64? = nil,
    directory: URL? = nil, createsSubfolder: Bool = true, smartExtraction: Bool = false,
    progress: ArchiveProgressHandler? = nil
  ) async throws -> URL {
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    try await CloudFiles.materializeArchive(url, progress: progress)
    let session = try await open(url, password: password)
    defer {
      sessions.removeValue(forKey: session.id)
      try? workspace.removeSession(session.id)
    }
    let state = try await checkedState(session)
    let parent = directory ?? url.deletingLastPathComponent()
    guard parent.isFileURL else { throw ArchiveError.invalidOperation }
    let maximumBytes = maximumBytes ?? Self.extractionLimit(in: parent)
    let destination = parent.appendingPathComponent(FinderSelection.extractionName(for: url))
    let transaction = try workspace.transactionDirectory(nextTo: destination)
    defer { try? workspace.removeTransaction(transaction) }
    let output = transaction.appendingPathComponent("contents")
    try FileManager.default.createDirectory(
      at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var source = state.source
    var descriptor = state.descriptor
    var extractionStart = 0.0
    // В tar.gz/tgz и аналогах сначала снимаем слой сжатия, затем извлекаем TAR.
    if ["gzip", "bzip2", "xz", "zstd", "lzma"].contains(descriptor.format),
      descriptor.entries.count == 1,
      descriptor.entries[0].path.lowercased().hasSuffix(".tar")
        || ["tgz", "tbz", "tbz2", "txz", "tzst"].contains(url.pathExtension.lowercased())
    {
      guard let entry = descriptor.entries.first, !entry.isSymbolicLink, entry.size <= maximumBytes
      else {
        throw ArchiveError.outputLimit
      }
      source = transaction.appendingPathComponent("inner.tar")
      await reporter.report(
        phase: .extracting, fraction: 0, processedBytes: 0, totalBytes: entry.size,
        completedFiles: 0, totalFiles: 1, currentFile: entry.path, outputURL: url)
      try await extractFile(
        entry, from: url, to: source, password: password,
        progress: reporter.engine(
          phase: .extracting, from: 0, to: 0.1, totalBytes: entry.size, itemBytes: entry.size,
          completedFiles: 0, totalFiles: 1, currentFile: entry.path, outputURL: url),
        // gzip хранит размер по модулю 4 ГиБ; целостность потока подтверждает его CRC.
        sizeLimit: descriptor.format == "gzip" ? maximumBytes : nil)
      extractionStart = 0.1
      descriptor = try await readArchive(source, password: password, in: transaction)
      guard descriptor.format == "tar" else { throw ArchiveError.invalidArchive }
    }
    let workload = try ArchiveWorkload(entries: descriptor.entries)
    // Отдельной проверки перед распаковкой нет: движок сверяет контрольную сумму каждого файла
    // при записи, а до успешного конца файлы лежат в закрытом временном каталоге.
    try await extractEntries(
      descriptor.entries, from: source, archiveDescriptor: descriptor, to: output,
      in: transaction, password: password, quarantineSource: url, maximumBytes: maximumBytes,
      reporter: reporter, start: extractionStart)
    await reporter.report(
      phase: .finalizing, fraction: 0.99, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    _ = try await checkedState(session)
    try Task.checkCancellation()
    let children = try DirectoryNames.listWithoutCompanions(output.path).map {
      output.appendingPathComponent($0)
    }
    if createsSubfolder {
      let result: URL
      if smartExtraction, children.count == 1, let only = children.first {
        // Один объект в корне: обёртка с именем архива только добавила бы лишний уровень.
        result = try ArchiveOutput.publish(
          only, proposed: parent.appendingPathComponent(only.lastPathComponent),
          isDirectory: try FileFingerprint(only).type == .typeDirectory)
      } else {
        result = try ArchiveOutput.publish(output, proposed: destination, isDirectory: true)
      }
      await reporter.report(
        phase: .finalizing, fraction: 1, processedBytes: workload.bytes,
        totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
      return result
    }
    for child in children {
      _ = try ArchiveOutput.publish(
        child, proposed: parent.appendingPathComponent(child.lastPathComponent),
        isDirectory: try FileFingerprint(child).type == .typeDirectory)
    }
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    return parent
  }

  /// Создаёт временный сеанс для проверки целостности и подтверждает неизменность архива после неё.
  public func testArchive(
    _ url: URL, password: String = "", progress: ArchiveProgressHandler? = nil
  ) async throws {
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    let session = try await open(url, password: password)
    defer {
      sessions.removeValue(forKey: session.id)
      try? workspace.removeSession(session.id)
    }
    let directory = try workspace.sessionDirectory(session.id)
    let workload = try? ArchiveWorkload(entries: session.entries)
    try await verify(
      url, password: .reading(password), in: directory,
      progress: progress == nil
        ? nil
        : reporter.engine(
          phase: .verifying, from: 0, to: 0.99, totalBytes: workload?.bytes ?? 0,
          totalFiles: workload?.files))
    _ = try await checkedState(session)
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: workload?.bytes,
      totalBytes: workload?.bytes, completedFiles: workload?.files, totalFiles: workload?.files)
  }

  /// Извлекает ровно одну запись через stdout и требует совпадения фактического и заявленного размера.
  private func extractFile(
    _ entry: ArchiveEntry, from archive: URL, to output: URL, password: String,
    progress: (@Sendable (EngineProgressUpdate) async -> Void)? = nil, sizeLimit: UInt64? = nil
  ) async throws {
    let secret = try EnginePassword.reading(password)
    try await runner(.background).run(
      arguments: ["x", "-so", "-spd", "-ssc", "-y", "-bso0", progress == nil ? "-bsp0" : "-bsp2"]
        + secret.arguments + ["--", archive.path, entry.path],
      input: secret.input, outputURL: output, limit: sizeLimit ?? entry.size, progress: progress)
    guard try sizeLimit != nil || FileFingerprint(output).size == entry.size else {
      throw ArchiveError.extractionMismatch
    }
  }
}

extension ArchiveService {
  /// Извлекает всю выборку одним запуском и публикует только проверенные корни.
  public func exportSelection(
    _ paths: [String], from session: ArchiveSession, to directory: URL, password: String = "",
    maximumBytes: UInt64? = nil,
    progress: ArchiveProgressHandler? = nil
  ) async throws -> [URL] {
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    let state = try await checkedState(session)
    guard directory.isFileURL else { throw ArchiveError.invalidOperation }
    let maximumBytes = maximumBytes ?? Self.extractionLimit(in: directory)
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    let roots = try ArchiveSelection.topLevelPaths(paths, entries: state.descriptor.entries)
    let selection = PathSubtrees(roots)
    let entries = state.descriptor.entries.filter { selection.contains($0.path) }
    _ = try ArchiveExtractionManifest(entries: entries, maximumBytes: maximumBytes)
    busy.insert(session.id)
    defer { busy.remove(session.id) }
    let transaction = try workspace.transactionDirectory(
      nextTo: directory.appendingPathComponent("selection"))
    defer { try? workspace.removeTransaction(transaction) }
    let output = transaction.appendingPathComponent("contents")
    try await extractEntries(
      entries, from: state.source, archiveDescriptor: state.descriptor, to: output,
      in: transaction, password: password, quarantineSource: state.url,
      maximumBytes: maximumBytes, reporter: reporter, start: 0)
    let workload = try ArchiveWorkload(entries: entries)
    await reporter.report(
      phase: .finalizing, fraction: 0.99, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    try Task.checkCancellation()
    _ = try await checkedState(session)
    var results: [URL] = []
    for path in roots {
      let proposed = directory.appendingPathComponent(String(path.split(separator: "/").last!))
      guard proposed.standardizedFileURL != state.url.standardizedFileURL else {
        throw ArchiveError.invalidOperation
      }
      results.append(
        try ArchiveOutput.publish(
          output.appendingPathComponent(path), proposed: proposed,
          isDirectory: state.entries[path]?.isDirectory != false))
    }
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    return results
  }

  /// Готовит выбранную запись или дерево рядом с целью и публикует после проверки исходного архива.
  public func exportItem(
    _ path: String, from session: ArchiveSession, to destination: URL, password: String = "",
    chooseUniqueName: Bool = false, maximumBytes: UInt64? = nil,
    progress: ArchiveProgressHandler? = nil
  ) async throws -> URL {
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    let state = try await checkedState(session)
    guard !busy.contains(session.id), destination.isFileURL else {
      throw ArchiveError.invalidOperation
    }
    let maximumBytes =
      maximumBytes ?? Self.extractionLimit(in: destination.deletingLastPathComponent())
    let entries = try ArchiveSelection.entries(for: path, in: state.descriptor.entries)
    let isDirectory = state.entries[path]?.isDirectory != false
    guard destination.standardizedFileURL != state.url.standardizedFileURL else {
      throw ArchiveError.invalidOperation
    }
    busy.insert(session.id)
    defer { busy.remove(session.id) }
    let transaction = try workspace.transactionDirectory(nextTo: destination)
    defer { try? workspace.removeTransaction(transaction) }
    let contents = transaction.appendingPathComponent("contents")
    try await extractEntries(
      entries, from: state.source, archiveDescriptor: state.descriptor, to: contents,
      in: transaction, password: password, quarantineSource: state.url,
      maximumBytes: maximumBytes, reporter: reporter, start: 0)
    let output = contents.appendingPathComponent(path)
    let workload = try ArchiveWorkload(entries: entries)
    await reporter.report(
      phase: .finalizing, fraction: 0.99, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    try Task.checkCancellation()
    _ = try await checkedState(session)
    let result: URL
    if chooseUniqueName {
      result = try ArchiveOutput.publish(output, proposed: destination, isDirectory: isDirectory)
    } else {
      try ArchiveOutput.publishExact(output, to: destination)
      result = destination
    }
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: workload.bytes,
      totalBytes: workload.bytes, completedFiles: workload.files, totalFiles: workload.files)
    return result
  }

  /// Все файлы многотомного архива с числовыми частями. Для остальных схем (`.z01`, `.part1.rar`)
  /// имена томов знает только движок, поэтому возвращается сам архив.
  private func volumes(of archive: URL, descriptor: Descriptor) throws -> [URL] {
    let suffix = archive.pathExtension
    guard descriptor.isMultipart, descriptor.format == "split", !suffix.isEmpty, suffix.count <= 8,
      suffix.allSatisfy({ $0.isASCII && $0.isNumber }), Int(suffix) == 1
    else { return [archive] }
    guard descriptor.volumeCount > 1, descriptor.volumeCount <= 10_000 else {
      throw ArchiveError.outputLimit
    }
    let stem = archive.deletingPathExtension()
    return (1...descriptor.volumeCount).map { index in
      let value = String(index)
      let padding = String(repeating: "0", count: max(0, suffix.count - value.count))
      return stem.appendingPathExtension(padding + value)
    }
  }

  /// Предел объёма распаковки защищает от архивов-бомб. Обычному большому архиву он не мешает:
  /// если место на диске есть, предел растёт вместе с ним.
  private static func extractionLimit(in directory: URL) -> UInt64 {
    let values = try? directory.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey
    ])
    let available = values?.volumeAvailableCapacityForImportantUsage ?? 0
    return max(100 * 1024 * 1024 * 1024, UInt64(max(0, available)))
  }

  /// Запускает движок один раз на всю выборку; `progress` получает долю этого запуска.
  ///
  /// Архив читается с места: копия перед распаковкой удваивала бы чтение и запись на диск.
  /// Замену архива во время работы ловит сверка отпечатков до публикации (её же повторяет
  /// `checkedState` вызывающей операции), а незаявленные файлы отклоняет manifest.
  private func extract(
    _ manifest: ArchiveExtractionManifest, of entries: [ArchiveEntry], from archive: URL,
    archiveDescriptor: Descriptor, to output: URL, in directory: URL, password: String,
    progress: (@Sendable (EngineProgressUpdate) async -> Void)?
  ) async throws {
    let volumes = try volumes(of: archive, descriptor: archiveDescriptor)
    let fingerprints = try volumes.map { try FileFingerprint($0) }
    if archiveDescriptor.isMultipart {
      // Отпечаток сеанса есть только у первого тома: остальные могли измениться после открытия.
      let latest = try await readArchive(archive, password: password, in: directory)
      guard latest.entries == archiveDescriptor.entries else { throw ArchiveError.archiveChanged }
    }
    let list = directory.appendingPathComponent("extract.list")
    try Self.writeNameList(entries.map(\.path), to: list)
    let secret = try EnginePassword.reading(password)
    let arguments =
      ["x", "-spd", "-ssc", "-r-", "-y", "-bso0", progress == nil ? "-bsp0" : "-bsp2"]
      + ["-scsUTF-8"] + secret.arguments
      + ["-i@" + list.path, "-o" + output.path, "--", archive.path]
    try await runner(.background).run(
      arguments: arguments, input: secret.input,
      outputURL: directory.appendingPathComponent("extract.log"), limit: 32 * 1024 * 1024,
      progress: progress,
      validateOutput: { try manifest.validate(output, complete: false) })
    if archiveDescriptor.isMultipart {
      guard try volumes.map({ try FileFingerprint($0) }) == fingerprints else {
        throw ArchiveError.archiveChanged
      }
    }
  }

  /// Извлекает записи в закрытый временный каталог и возвращает файлам их даты и права.
  private func extractEntries(
    _ entries: [ArchiveEntry], from archive: URL, archiveDescriptor: Descriptor, to output: URL,
    in transaction: URL, password: String, quarantineSource: URL, maximumBytes: UInt64,
    reporter: ArchiveProgressReporter, start: Double
  ) async throws {
    let manifest = try ArchiveExtractionManifest(entries: entries, maximumBytes: maximumBytes)
    try FileManager.default.createDirectory(
      at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if !entries.isEmpty {
      let workload = try ArchiveWorkload(entries: entries)
      await reporter.report(
        phase: .extracting, fraction: start, processedBytes: 0, totalBytes: workload.bytes,
        completedFiles: 0, totalFiles: workload.files,
        currentFile: (entries.first(where: { !$0.isDirectory && $0.size > 0 })
          ?? entries.first(where: { !$0.isDirectory }))?.path)
      try await extract(
        manifest, of: entries, from: archive, archiveDescriptor: archiveDescriptor, to: output,
        in: transaction, password: password,
        progress: reporter.engine(
          phase: .extracting, from: start, to: 0.98, totalBytes: workload.bytes,
          totalFiles: workload.files))
    }
    try await BlockingWork.run(priority: .utility) {
      try Self.restoreAttributes(
        entries, manifest: manifest, in: output, quarantineSource: quarantineSource)
    }
  }

  /// Сверяет извлечённые файлы со списком и переносит на них quarantine, даты и права.
  private static func restoreAttributes(
    _ entries: [ArchiveEntry], manifest: ArchiveExtractionManifest, in output: URL,
    quarantineSource: URL
  ) throws {
    let extracted = try manifest.validate(output, complete: true)
    let quarantine = try Quarantine(of: quarantineSource)
    // Запись расширенного атрибута требует прав на файл, поэтому права архива ставятся после неё.
    for path in extracted {
      try Task.checkCancellation()
      try quarantine?.apply(to: output.path + "/" + path)
    }
    // Сначала вложенные объекты: изменение содержимого обновило бы дату уже готовой папки.
    let deepestFirst = entries.filter { extracted.contains($0.path) }
      .map { (entry: $0, length: $0.path.utf8.count) }
      .sorted { $0.length > $1.length }
    for (entry, _) in deepestFirst {
      try Task.checkCancellation()
      let attributes = RestoredAttributes(
        created: entry.createdAt, modified: entry.modifiedAt,
        permissions: entry.permissions.flatMap(Self.permissions))
      try attributes.apply(to: output.path + "/" + entry.path)
    }
    try quarantine?.apply(to: output.path)
  }
}

extension ArchiveService {
  /// Считает суммы файлов выборки: каждый файл извлекается в приватный каталог сеанса,
  /// хешируется потоково и сразу удаляется. Папки заменяются содержащимися в них файлами.
  public func checksums(
    of paths: [String], in session: ArchiveSession, password: String = "",
    progress: ArchiveProgressHandler? = nil
  ) async throws -> [ChecksumRecord] {
    let reporter = ArchiveProgressReporter(progress, pause: pause)
    await reporter.report(phase: .preparing)
    let state = try await checkedState(session)
    guard !busy.contains(session.id) else { throw ArchiveError.operationInProgress }
    let roots = try ArchiveSelection.topLevelPaths(paths, entries: state.descriptor.entries)
    let selection = PathSubtrees(roots)
    let files = state.descriptor.entries
      .filter { !$0.isDirectory && !$0.isSymbolicLink && selection.contains($0.path) }
      .sorted { $0.path < $1.path }
    guard !files.isEmpty else { throw ArchiveError.unsupportedEntry }
    for entry in files { try ArchiveListing.validatePath(entry.path) }
    let totalBytes = files.reduce(UInt64(0)) { $0 &+ $1.size }
    busy.insert(session.id)
    defer { busy.remove(session.id) }
    let directory = try workspace.sessionDirectory(session.id).appendingPathComponent(
      "checksums-" + UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    var records: [ChecksumRecord] = []
    var doneBytes: UInt64 = 0
    for batch in Self.checksumBatches(files) {
      let output = directory.appendingPathComponent("batch")
      try FileManager.default.createDirectory(
        at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: output) }
      let batchBytes = batch.reduce(UInt64(0)) { $0 &+ $1.size }
      let batchStart = doneBytes
      let doneFiles = records.count
      /// 80% веса порции занимает извлечение, 20% — хеширование.
      let report: @Sendable (ArchiveProgress.Phase, Double, Int, String?) async -> Void = {
        phase, stage, completed, name in
        let bytes = Double(batchStart) + Double(batchBytes) * stage
        let fraction =
          totalBytes == 0
          ? (Double(doneFiles) + Double(batch.count) * stage) / Double(files.count)
          : bytes / Double(totalBytes)
        await reporter.report(
          phase: phase, fraction: min(fraction, 0.99), processedBytes: UInt64(bytes),
          totalBytes: totalBytes, completedFiles: completed, totalFiles: files.count,
          currentFile: name)
      }
      let manifest = try ArchiveExtractionManifest(entries: batch, maximumBytes: .max)
      var extractProgress: (@Sendable (EngineProgressUpdate) async -> Void)?
      if progress != nil {
        extractProgress = { update in
          await report(.extracting, 0.8 * update.fraction, doneFiles, update.file)
        }
      }
      try await extract(
        manifest, of: batch, from: state.source, archiveDescriptor: state.descriptor, to: output,
        in: directory, password: password, progress: extractProgress)
      try manifest.validate(output, complete: true)
      for entry in batch {
        let hashed = doneBytes - batchStart
        let completed = records.count
        var hashProgress: (@Sendable (UInt64, UInt64) async -> Void)?
        if progress != nil {
          hashProgress = { processed, _ in
            let part = batchBytes == 0 ? 1 : Double(hashed &+ processed) / Double(batchBytes)
            await report(.verifying, 0.8 + 0.2 * part, completed, entry.path)
          }
        }
        records.append(
          try await ArchiveChecksums.compute(
            fileAt: output.appendingPathComponent(entry.path), id: entry.path, name: entry.path,
            progress: hashProgress))
        doneBytes &+= entry.size
      }
    }
    try Task.checkCancellation()
    let latest = try await checkedState(session)
    guard latest.digest == state.digest else { throw ArchiveError.archiveChanged }
    await reporter.report(
      phase: .finalizing, fraction: 1, processedBytes: totalBytes, totalBytes: totalBytes,
      completedFiles: files.count, totalFiles: files.count)
    return records
  }

  /// Делит файлы на порции, которые извлекаются одним запуском движка: отдельный запуск на каждый
  /// файл в solid-архиве заново распаковывал бы всё, что лежит перед ним. Порция ограничивает
  /// временное место на диске. Имена, которые совпадают без учёта регистра, извлекаются врозь.
  private static func checksumBatches(_ files: [ArchiveEntry]) -> [[ArchiveEntry]] {
    let limit: UInt64 = 512 * 1024 * 1024
    guard (try? ArchiveExtractionManifest(entries: files, maximumBytes: .max)) != nil else {
      return files.map { [$0] }
    }
    var batches: [[ArchiveEntry]] = []
    var bytes: UInt64 = 0
    for entry in files {
      let sum = bytes.addingReportingOverflow(entry.size)
      if batches.isEmpty || sum.overflow || sum.partialValue > limit {
        batches.append([entry])
        bytes = entry.size
      } else {
        batches[batches.count - 1].append(entry)
        bytes = sum.partialValue
      }
    }
    return batches
  }
}
