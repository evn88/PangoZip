import Darwin
import Foundation

extension ArchiveService {
  enum Mutation: Sendable {
    case add([URL], String, Bool)
    case delete([String])
    case save([ArchiveEdit])
  }

  /// Проверенное изменение: файлы для движка уже лежат в закрытом каталоге.
  struct PreparedMutation {
    /// Команда движка: «a» добавляет и заменяет, «d» удаляет.
    let command: String
    var names: [String] = []
    var removed: Set<String> = []
    var savedEdits: [ArchiveEdit] = []
    var editFingerprints: [UUID: FileFingerprint] = [:]

    /// Требует, чтобы в новом архиве изменилось только то, что меняли.
    func validate(_ descriptor: Descriptor, against state: SessionState) throws {
      let entries = descriptor.contents.index
      guard descriptor.format == state.descriptor.format,
        removed.allSatisfy({ entries[$0] == nil }),
        command == "d" || names.allSatisfy({ entries[$0] != nil })
      else { throw ArchiveError.extractionMismatch }
      let changed = PathSubtrees(names)
      for (path, entry) in state.entries where !entry.isDirectory && !changed.contains(path) {
        guard let current = entries[path], current.size == entry.size,
          current.checksum == entry.checksum, current.isEncrypted == entry.isEncrypted
        else { throw ArchiveError.extractionMismatch }
      }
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

  /// Собирает обновлённый архив рядом с оригиналом, проверяет его и только затем согласованно
  /// заменяет оригинал. До замены оригинал лишь читается.
  func mutate(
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
    let change = try await prepare(mutation, state: state, session: session, inputs: inputs)
    let selection = try Self.nameArguments(
      "-i", change.names, list: transaction.appendingPathComponent("items.list"))
    // «-sae» оставляет имя архива как есть: без него к имени без расширения добавилось бы «.zip».
    var arguments = [
      change.command, "-t" + state.descriptor.format, "-sae", "-spd", "-ssc", "-snl", "-y",
      "-scsUTF-8",
      "-bsp0",
    ]
    arguments += selection + writePassword.arguments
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
    try change.validate(descriptor, against: state)
    try Task.checkCancellation()
    _ = try await checkedState(session)
    let undo = UndoState(
      url: undoURL, fingerprint: try FileFingerprint(undoURL), digest: try await undoDigest,
      descriptor: state.descriptor)
    let digest = try await workingDigest
    try Task.checkCancellation()
    let validated = try await checkedState(session)
    try replaceOriginal(validated, with: working, editFingerprints: change.editFingerprints)
    var updated = state
    updated.fingerprint = try FileFingerprint(state.url)
    updated.digest = digest
    updated.descriptor = descriptor
    updated.cache.removeAll()
    updated.undo = undo
    for edit in change.savedEdits where !retainingWorkingCopies {
      try? manager.removeItem(at: edit.fileURL.deletingLastPathComponent())
      updated.edits.removeValue(forKey: edit.id)
    }
    sessions[session.id] = updated
    retainedUndo = true
    if let previous = state.undo { try? manager.removeItem(at: previous.url) }
    return snapshot(id: session.id, state: updated)
  }

  /// Проверяет изменение и готовит для движка файлы и список имён.
  private func prepare(
    _ mutation: Mutation, state: SessionState, session: ArchiveSession, inputs: URL
  ) async throws -> PreparedMutation {
    switch mutation {
    case .add(let urls, let destination, let skipsSystemFiles):
      return try await prepareAddition(
        of: urls, into: destination, skippingSystemFiles: skipsSystemFiles, state: state,
        inputs: inputs)
    case .delete(let paths):
      return try prepareDeletion(of: paths, state: state)
    case .save(let edits):
      return try await prepareSaving(of: edits, state: state, session: session, inputs: inputs)
    }
  }

  private func prepareAddition(
    of urls: [URL], into destination: String, skippingSystemFiles: Bool, state: SessionState,
    inputs: URL
  ) async throws -> PreparedMutation {
    guard !urls.isEmpty else { throw ArchiveError.invalidOperation }
    if !destination.isEmpty {
      try ArchiveListing.validatePath(destination)
      guard
        state.entries[destination]?.isDirectory == true
          || state.entries.keys.contains(where: { $0.hasPrefix(destination + "/") })
      else { throw ArchiveError.invalidOperation }
    }
    var change = PreparedMutation(command: "a")
    let archivePath = state.url.resolvingSymlinksInPath().standardizedFileURL.path
    for url in urls {
      guard url.isFileURL else { throw ArchiveError.invalidOperation }
      let path = url.resolvingSymlinksInPath().standardizedFileURL.path
      let type = try FileFingerprint(url).type
      guard path != archivePath, !(type == .typeDirectory && archivePath.hasPrefix(path + "/"))
      else { throw ArchiveError.invalidOperation }
      if skippingSystemFiles, SystemFiles.isSystemName(url.lastPathComponent) { continue }
      let name =
        destination.isEmpty ? url.lastPathComponent : destination + "/" + url.lastPathComponent
      try ArchiveListing.validatePath(name)
      guard
        !state.edits.values.contains(where: {
          $0.entry.path == name || $0.entry.path.hasPrefix(name + "/")
        })
      else { throw ArchiveError.activeEdits }
      try await StagedFiles.copy(
        url, to: inputs.appendingPathComponent(name), skippingSystemFiles: skippingSystemFiles,
        cloning: true)
      change.names.append(name)
    }
    guard !change.names.isEmpty else { throw ArchiveError.invalidOperation }
    return change
  }

  private func prepareDeletion(of paths: [String], state: SessionState) throws -> PreparedMutation {
    let selection = PathSubtrees(
      try ArchiveSelection.topLevelPaths(paths, entries: state.descriptor.entries))
    var change = PreparedMutation(command: "d")
    change.removed = Set(state.entries.keys.filter(selection.contains))
    guard !state.edits.values.contains(where: { change.removed.contains($0.entry.path) }) else {
      throw ArchiveError.activeEdits
    }
    change.names = change.removed.sorted()
    return change
  }

  private func prepareSaving(
    of edits: [ArchiveEdit], state: SessionState, session: ArchiveSession, inputs: URL
  ) async throws -> PreparedMutation {
    guard !edits.isEmpty, Set(edits.map(\.id)).count == edits.count else {
      throw ArchiveError.invalidOperation
    }
    var change = PreparedMutation(command: "a")
    for edit in edits {
      guard edit.sessionID == session.id, state.edits[edit.id] == edit,
        state.entries[edit.entry.path] != nil
      else { throw ArchiveError.archiveChanged }
      let signature = try FileFingerprint(edit.fileURL)
      guard signature.type == .typeRegular else { throw ArchiveError.unsupportedEntry }
      change.editFingerprints[edit.id] = signature
      let target = inputs.appendingPathComponent(edit.entry.path)
      try await StagedFiles.copy(edit.fileURL, to: target)
      if let mode = edit.entry.permissions, let permissions = Self.permissions(from: mode) {
        try FileManager.default.setAttributes(
          [.posixPermissions: permissions], ofItemAtPath: target.path)
      }
      change.names.append(edit.entry.path)
    }
    change.savedEdits = edits
    return change
  }

  /// Переводит обычные Unix-права из текстового режима, не восстанавливая специальные биты.
  static func permissions(from mode: String) -> Int? {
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

  /// Согласованная замена сравнивает fingerprint непосредственно перед атомарной публикацией.
  func replaceOriginal(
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
  static func digest(of url: URL, known: Data?) async throws -> Data {
    if let known { return known }
    return try await ArchiveContentDigest.hash(url)
  }

  /// Делает независимый экземпляр архива: клон APFS, а где он невозможен — полную копию.
  static func duplicateArchive(_ source: URL, to destination: URL) async throws {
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
}
