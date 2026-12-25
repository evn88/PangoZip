import Darwin
import Foundation

/// Сопоставляет вывод движка с заранее проверенными записями и их синтетическими папками.
struct ArchiveExtractionManifest: Sendable {
  let paths: [String: ArchiveEntry]
  /// Сколько система может дописать в «._Имя» и «.DS_Store» сверх данных из архива.
  private static let attributesReserve: UInt64 = 1024 * 1024

  /// Отклоняет ссылки, неоднозначные имена и превышение общего лимита до запуска движка.
  init(entries: [ArchiveEntry], maximumBytes: UInt64) throws {
    var paths: [String: ArchiveEntry] = [:]
    var normalized: [String: String] = [:]
    var total: UInt64 = 0
    /// На томах без учёта регистра «Docs» и «docs» — одна папка, и файлы перезаписали бы друг друга.
    func register(_ path: String, _ entry: ArchiveEntry) throws {
      if let previous = normalized.updateValue(path, forKey: Self.normalize(path)),
        previous != path
      {
        throw ArchiveError.duplicatePath
      }
      if let existing = paths.updateValue(entry, forKey: path),
        existing.isDirectory != entry.isDirectory
      {
        throw ArchiveError.duplicatePath
      }
    }
    paths.reserveCapacity(entries.count)
    normalized.reserveCapacity(entries.count)
    for entry in entries {
      try ArchiveListing.validatePath(entry.path)
      guard !entry.isSymbolicLink else { throw ArchiveError.unsupportedExtraction }
      let sum = total.addingReportingOverflow(entry.isDirectory ? 0 : entry.size)
      guard !sum.overflow, sum.partialValue <= maximumBytes else { throw ArchiveError.outputLimit }
      total = sum.partialValue
      try register(entry.path, entry)
      // Папки без своей записи. Если папка уже известна, известны и все, в которых она лежит.
      for folder in Array(entry.path.enclosingFolders).reversed() {
        let path = String(folder)
        if let existing = paths[path] {
          guard existing.isDirectory else { throw ArchiveError.duplicatePath }
          break
        }
        try register(path, ArchiveEntry(path: path, isDirectory: true))
      }
    }
    self.paths = paths
  }

  private static func normalize(_ path: String) -> String {
    let isASCII = path.utf8.allSatisfy { $0 < 0x80 }
    return (isASCII ? path : path.precomposedStringWithCanonicalMapping).lowercased()
  }

  /// lstat и ручной обход не следуют ссылкам; незаявленные файлы нельзя опубликовать.
  /// Возвращает фактически извлечённые пути. С `complete` удаляет «.DS_Store», который положил
  /// Finder: в архиве его не было, и к пользователю он попасть не должен.
  @discardableResult
  func validate(_ directory: URL, complete: Bool) throws -> Set<String> {
    var seen: Set<String> = []
    func visit(_ parent: String, prefix: String) throws {
      try Task.checkCancellation()
      for name in try DirectoryNames.list(parent) {
        let path = prefix + name
        let child = parent + "/" + name
        // «._Имя» рядом с заявленным «Имя» хранит его атрибуты. На томах без расширенных
        // атрибутов такой файл создаёт и дополняет сама система, поэтому со списком сверяется
        // только его тип, а размер ограничен с запасом на атрибуты.
        let isCompanion =
          DirectoryNames.appleDoubleOwner(of: name).map { paths[prefix + $0] != nil } ?? false
        let isFinderMetadata = DirectoryNames.isFinderMetadata(name)
        let isLeftByFinder = isFinderMetadata && !isCompanion && paths[path] == nil
        var status = stat()
        guard lstat(child, &status) == 0 else {
          // Finder мог убрать свой файл между чтением папки и этой проверкой.
          if isLeftByFinder, errno == ENOENT { continue }
          throw CocoaError(.fileReadUnknown)
        }
        let type = status.st_mode & S_IFMT
        if isLeftByFinder || isCompanion {
          guard type == S_IFREG, status.st_nlink == 1 else {
            throw ArchiveError.unsupportedExtraction
          }
          let declared = paths[path]?.size ?? 0
          guard UInt64(max(0, status.st_size)) <= declared.addingClamped(Self.attributesReserve)
          else { throw ArchiveError.outputLimit }
          if complete, isLeftByFinder, unlink(child) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          }
          continue
        }
        guard let entry = paths[path] else { throw ArchiveError.extractionMismatch }
        guard type == (entry.isDirectory ? S_IFDIR : S_IFREG),
          entry.isDirectory || status.st_nlink == 1
        else { throw ArchiveError.unsupportedExtraction }
        // Права архива применяются после quarantine; до этого staging должен оставаться доступным.
        let permissions: mode_t = entry.isDirectory ? 0o700 : 0o600
        if status.st_mode & 0o7777 != permissions,
          fchmodat(AT_FDCWD, child, permissions, AT_SYMLINK_NOFOLLOW) != 0
        {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if !entry.isDirectory {
          // «.DS_Store» из архива Finder мог уже переписать под себя.
          let limit =
            isFinderMetadata ? entry.size.addingClamped(Self.attributesReserve) : entry.size
          guard status.st_size >= 0, UInt64(status.st_size) <= limit else {
            throw ArchiveError.outputLimit
          }
          if complete, !isFinderMetadata, UInt64(status.st_size) != entry.size {
            throw ArchiveError.extractionMismatch
          }
        }
        seen.insert(path)
        if entry.isDirectory { try visit(child, prefix: path + "/") }
      }
    }
    try visit(directory.path, prefix: "")
    if complete {
      let isComplete = paths.keys.allSatisfy { path in
        if seen.contains(path) { return true }
        // AppleDouble мог стать расширенными атрибутами своего файла и отдельно не появиться.
        let slash = path.lastIndex(of: "/")
        let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
        guard let owner = DirectoryNames.appleDoubleOwner(of: name),
          paths[path]?.isDirectory == false
        else { return false }
        return seen.contains((slash.map { String(path[...$0]) } ?? "") + owner)
      }
      guard isComplete else { throw ArchiveError.extractionMismatch }
    }
    return seen
  }
}

extension UInt64 {
  /// Сумма, которая при переполнении останавливается на максимуме.
  fileprivate func addingClamped(_ other: UInt64) -> UInt64 {
    let sum = addingReportingOverflow(other)
    return sum.overflow ? .max : sum.partialValue
  }
}
