import Darwin
import Foundation

extension ArchiveService {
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
      descriptor.entries, roots: nil, from: source, archiveDescriptor: descriptor, to: output,
      in: transaction, password: password, quarantineSource: url, maximumBytes: maximumBytes,
      reporter: reporter, start: extractionStart)
    await reporter.reportFinalizing(0.99, of: workload)
    _ = try await checkedState(session)
    try Task.checkCancellation()
    // Finder мог положить свой «.DS_Store» и после сверки со списком.
    let children = try DirectoryNames.listWithoutCompanions(output.path).filter { name in
      !DirectoryNames.isFinderMetadata(name) || descriptor.entries.contains { $0.path == name }
    }.map { output.appendingPathComponent($0) }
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
      await reporter.reportFinalizing(1, of: workload)
      return result
    }
    for child in children {
      _ = try ArchiveOutput.publish(
        child, proposed: parent.appendingPathComponent(child.lastPathComponent),
        isDirectory: try FileFingerprint(child).type == .typeDirectory)
    }
    await reporter.reportFinalizing(1, of: workload)
    return parent
  }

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
      entries, roots: roots, from: state.source, archiveDescriptor: state.descriptor, to: output,
      in: transaction, password: password, quarantineSource: state.url,
      maximumBytes: maximumBytes, reporter: reporter, start: 0)
    let workload = try ArchiveWorkload(entries: entries)
    await reporter.reportFinalizing(0.99, of: workload)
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
    await reporter.reportFinalizing(1, of: workload)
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
      entries, roots: [path], from: state.source, archiveDescriptor: state.descriptor, to: contents,
      in: transaction, password: password, quarantineSource: state.url,
      maximumBytes: maximumBytes, reporter: reporter, start: 0)
    let output = contents.appendingPathComponent(path)
    let workload = try ArchiveWorkload(entries: entries)
    await reporter.reportFinalizing(0.99, of: workload)
    try Task.checkCancellation()
    _ = try await checkedState(session)
    let result: URL
    if chooseUniqueName {
      result = try ArchiveOutput.publish(output, proposed: destination, isDirectory: isDirectory)
    } else {
      try ArchiveOutput.publishExact(output, to: destination)
      result = destination
    }
    await reporter.reportFinalizing(1, of: workload)
    return result
  }

  /// Запускает движок один раз на всю выборку; `progress` получает долю этого запуска.
  ///
  /// `names` — что извлечь; папка в списке означает всё её содержимое, nil — весь архив. Список
  /// должен быть коротким: движок сверяет с ним каждую запись, и на папке в сто тысяч файлов
  /// перечисление их всех стоило бы дороже самой распаковки.
  ///
  /// Архив читается с места: копия перед распаковкой удваивала бы чтение и запись на диск.
  /// Замену архива во время работы ловит сверка отпечатков до публикации (её же повторяет
  /// `checkedState` вызывающей операции), а незаявленные файлы отклоняет manifest.
  func extract(
    _ manifest: ArchiveExtractionManifest, names: [String]?, from archive: URL,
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
    let secret = try EnginePassword.reading(password)
    var arguments = ["x", "-spd", "-ssc", "-r-", "-y", "-bso0", "-scsUTF-8"]
    arguments.append(progress == nil ? "-bsp0" : "-bsp2")
    arguments += secret.arguments
    if let names {
      arguments += try Self.nameArguments(
        "-i", names, list: directory.appendingPathComponent("extract.list"))
    }
    arguments += ["-o" + output.path, "--", archive.path]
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
  /// `roots` — выбранные объекты, внутри которых лежат все записи; nil — выбран весь архив.
  func extractEntries(
    _ entries: [ArchiveEntry], roots: [String]?, from archive: URL,
    archiveDescriptor: Descriptor, to output: URL, in transaction: URL, password: String,
    quarantineSource: URL, maximumBytes: UInt64, reporter: ArchiveProgressReporter, start: Double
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
        manifest, names: roots, from: archive, archiveDescriptor: archiveDescriptor, to: output,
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

  /// Извлекает ровно одну запись через stdout и требует совпадения фактического и заявленного размера.
  func extractFile(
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

  /// Все файлы многотомного архива с числовыми частями. Для остальных схем (`.z01`, `.part1.rar`)
  /// имена томов знает только движок, поэтому возвращается сам архив.
  func volumes(of archive: URL, descriptor: Descriptor) throws -> [URL] {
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
  static func extractionLimit(in directory: URL) -> UInt64 {
    let values = try? directory.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey
    ])
    let available = values?.volumeAvailableCapacityForImportantUsage ?? 0
    return max(100 * 1024 * 1024 * 1024, UInt64(max(0, available)))
  }

  /// Сверяет извлечённые файлы со списком и переносит на них quarantine, даты и права.
  static func restoreAttributes(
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
