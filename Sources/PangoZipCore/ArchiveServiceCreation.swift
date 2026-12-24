import Foundation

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
    let sources = try Self.archiveSources(
      urls, excludingSystemFiles: compression.excludesSystemFiles, transaction: transaction)
    // Движок читает файлы прямо с их места: копия во временную папку удвоила бы запись на диск
    // и отложила бы начало сжатия на всё время копирования. Обход смотрит только метаданные.
    // Явный тип замыкания: в тернарном операторе компилятор не выводит асинхронный тип.
    var counting: (@Sendable (Int) async -> Void)?
    if progress != nil {
      counting = { count in await reporter.report(phase: .preparing, totalFiles: count) }
    }
    let scan = try await ArchiveSourceScan.scan(
      sources, skippingSystemFiles: compression.excludesSystemFiles, progress: counting)
    let workload = ArchiveWorkload(bytes: scan.bytes, files: scan.files)
    let inclusions = try Self.nameArguments(
      "-i", sources.map(\.url.path), list: transaction.appendingPathComponent("items.list"))
    let exclusions = try Self.nameArguments(
      "-x", scan.excluded, list: transaction.appendingPathComponent("exclude.list"))
    let settings = CompressionOptions(
      format: format, level: compression.level, solid: compression.solid,
      threads: compression.threads, volumeSizeMB: compression.volumeSizeMB,
      encryptsFileNames: compression.encryptsFileNames)
    let isCompressedTar = format == "tar.gz" || format == "tar.xz"
    let working = transaction.appendingPathComponent("working." + format)
    // Многотомный результат: 7zz добавляет к имени .001, .002 и так далее.
    let measured =
      settings.volumeSizeMB == nil ? working : URL(fileURLWithPath: working.path + ".001")
    let target =
      finder.reserve(
        proposed: proposedURL, format: format, volumes: settings.volumeSizeMB != nil,
        sources: sources.map(\.url)) ?? proposedURL
    await reporter.report(
      phase: .compressing, fraction: 0, processedBytes: 0, totalBytes: workload.bytes,
      totalFiles: workload.files)
    let secret = try EnginePassword.writing(password)
    // -r- отключает рекурсивный поиск по имени: без него объект с «*» или «?» в имени искался бы
    // во всех вложенных папках своего родителя. Содержимое выбранных папок добавляется целиком.
    let selection = ["-spd", "-ssc", "-snl", "-r-", "-scsUTF-8"] + inclusions + exclusions
    let engineProgress = reporter.engine(
      phase: .compressing, from: 0, to: 0.9, totalBytes: workload.bytes, totalFiles: workload.files,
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
    let volumes = settings.volumeSizeMB == nil ? [] : try Self.createdVolumes(of: working)
    let primary = volumes.first ?? working
    await reporter.report(
      phase: .verifying, fraction: 0.9, processedBytes: 0, totalBytes: workload.bytes,
      totalFiles: workload.files, outputURL: primary)
    try await verify(
      primary, password: password.isEmpty ? .none : .reading(password), in: transaction,
      progress: reporter.engine(
        phase: .verifying, from: 0.9, to: 0.99, totalBytes: workload.bytes,
        totalFiles: workload.files,
        outputURL: primary))
    // Список не разбирается: проверка уже прочитала и оглавление, и данные, а имена проверил обход.
    try Task.checkCancellation()
    guard initialGeneration == generation else { throw ArchiveError.sessionExpired }
    await reporter.reportFinalizing(0.99, of: workload, outputURL: primary)
    try Task.checkCancellation()
    guard initialGeneration == generation else { throw ArchiveError.sessionExpired }
    // Место пустого файла освобождается прямо перед переносом: архив занимает то же имя.
    finder.finish()
    let result: URL
    if !volumes.isEmpty || isCompressedTar {
      // Составные расширения и наборы томов публикуются под общим свободным именем.
      let base = String(working.lastPathComponent.dropLast(format.count + 1))
      let items = (volumes.isEmpty ? [working] : volumes).map {
        (source: $0, suffix: String($0.lastPathComponent.dropFirst(base.count)))
      }
      result = try ArchiveOutput.publishSet(
        items, parent: target.deletingLastPathComponent(),
        stem: ArchiveOutput.stem(of: target, removing: "." + format))[0]
    } else {
      result = try ArchiveOutput.publish(working, proposed: target, isDirectory: false)
    }
    await reporter.reportFinalizing(1, of: workload, outputURL: result)
    return result
  }

  /// Отбирает объекты для архива: без повторов, вложенных в уже выбранные папки и служебных.
  private static func archiveSources(
    _ urls: [URL], excludingSystemFiles: Bool, transaction: URL
  ) throws -> [ArchiveSource] {
    var sources: [ArchiveSource] = []
    var names: Set<String> = []
    var seen: Set<URL> = []
    let selected = Set(urls.map { $0.standardizedFileURL.path })
    let workingPath = transaction.resolvingSymlinksInPath().path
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
      guard !workingPath.hasPrefix(resolved + "/") else { throw ArchiveError.invalidOperation }
      let name = url.lastPathComponent
      if excludingSystemFiles, SystemFiles.isSystemName(name) { continue }
      try ArchiveListing.validatePath(name)
      // Объекты из разных папок с одинаковым именем заняли бы одно место в корне архива.
      guard names.insert(name).inserted else { throw ArchiveError.duplicatePath }
      sources.append(ArchiveSource(url: path, name: name))
    }
    guard !sources.isEmpty else { throw ArchiveError.invalidOperation }
    return sources
  }

  /// Находит готовые тома по числовому суффиксу; проверка и чтение идут по первому из них.
  private static func createdVolumes(of archive: URL) throws -> [URL] {
    let prefix = archive.lastPathComponent + "."
    let volumes = try FileManager.default.contentsOfDirectory(
      at: archive.deletingLastPathComponent(), includingPropertiesForKeys: nil
    ).filter {
      let suffix = $0.lastPathComponent.dropFirst(prefix.count)
      return $0.lastPathComponent.hasPrefix(prefix) && !suffix.isEmpty
        && suffix.allSatisfy { $0.isASCII && $0.isNumber }
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard volumes.first?.lastPathComponent == prefix + "001" else {
      throw ArchiveError.invalidArchive
    }
    return volumes
  }
}
