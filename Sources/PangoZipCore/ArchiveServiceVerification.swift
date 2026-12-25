import Foundation

extension ArchiveService {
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
    await reporter.reportFinalizing(1, of: workload)
  }

  /// Проверяет целостность движком и удаляет временный журнал независимо от результата.
  /// `path` ограничивает проверку одной записью.
  func verify(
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
    defer { try? TemporaryWorkspace.removeTree(directory) }
    var records: [ChecksumRecord] = []
    var doneBytes: UInt64 = 0
    for batch in Self.checksumBatches(files) {
      let output = directory.appendingPathComponent("batch")
      try FileManager.default.createDirectory(
        at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      // Папка следующей порции носит то же имя, поэтому эта должна исчезнуть наверняка.
      defer { try? TemporaryWorkspace.removeTree(output) }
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
        manifest, names: batch.map(\.path), from: state.source,
        archiveDescriptor: state.descriptor, to: output, in: directory, password: password,
        progress: extractProgress)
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
        let file = output.appendingPathComponent(entry.path)
        // «.DS_Store» список сверяет без размера, а сумма нужна именно от файла из архива.
        guard try FileFingerprint(file).size == entry.size else {
          throw ArchiveError.extractionMismatch
        }
        records.append(
          try await ArchiveChecksums.compute(
            fileAt: file, id: entry.path, name: entry.path, progress: hashProgress))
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
  static func checksumBatches(_ files: [ArchiveEntry]) -> [[ArchiveEntry]] {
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
