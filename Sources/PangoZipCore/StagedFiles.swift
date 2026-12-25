import Darwin
import Foundation

struct FileFingerprint: Equatable, Sendable {
  let size: UInt64
  let modified: Date
  let inode: UInt64
  let type: FileAttributeType
  let changedSeconds: Int
  let changedNanoseconds: Int

  /// Снимает метаданные файла, включая inode и ctime, для обнаружения замены или правки.
  init(_ url: URL) throws {
    var status = stat()
    guard lstat(url.path, &status) == 0 else { throw CocoaError(.fileReadUnknown) }
    changedSeconds = status.st_ctimespec.tv_sec
    changedNanoseconds = status.st_ctimespec.tv_nsec
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    modified = attributes[.modificationDate] as? Date ?? .distantPast
    inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    type = attributes[.type] as? FileAttributeType ?? .typeUnknown
  }
}

enum StagedFiles {
  /// Копирует вне исполнителя actor; отмена передаётся копированию и ожидает его завершения.
  /// `cloning` разрешает вместо копии мгновенный клон APFS, который не занимает места на диске.
  static func copy(
    _ source: URL, to destination: URL, skippingSystemFiles: Bool = false, cloning: Bool = false
  ) async throws {
    try await BlockingWork.run {
      try copyBlocking(
        source, to: destination, skippingSystemFiles: skippingSystemFiles, cloning: cloning)
    }
  }

  /// Клон обычного файла: другой том или файловая система без клонов дают false.
  static func clone(_ source: URL, to destination: URL) -> Bool {
    guard clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
      return false
    }
    // Клон наследует блокировку файла в Finder, и временную папку не удалось бы убрать.
    _ = lchflags(destination.path, 0)
    return true
  }

  /// Не следует исходным ссылкам; проверяет стабильность обычных файлов и сохраняет их атрибуты.
  private static func copyBlocking(
    _ source: URL, to destination: URL, skippingSystemFiles: Bool, cloning: Bool
  ) throws {
    try Task.checkCancellation()
    let manager = FileManager.default
    let attributes = try manager.attributesOfItem(atPath: source.path)
    let type = attributes[.type] as? FileAttributeType
    guard [.typeRegular, .typeDirectory, .typeSymbolicLink].contains(type) else {
      throw ArchiveError.unsupportedEntry
    }
    guard (try? manager.attributesOfItem(atPath: destination.path)) == nil else {
      throw ArchiveError.duplicatePath
    }
    try manager.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    if type == .typeSymbolicLink {
      try manager.createSymbolicLink(
        atPath: destination.path,
        withDestinationPath: manager.destinationOfSymbolicLink(atPath: source.path))
    } else if type == .typeDirectory {
      try manager.createDirectory(
        at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      for child in try DirectoryNames.list(source.path) {
        if skippingSystemFiles, SystemFiles.isSystemName(child) { continue }
        try ArchiveListing.validatePath(child)
        try copyBlocking(
          source.appendingPathComponent(child), to: destination.appendingPathComponent(child),
          skippingSystemFiles: skippingSystemFiles, cloning: cloning)
      }
    } else if !cloning || !clone(source, to: destination) {
      let before = try FileFingerprint(source)
      let input = try FileBlocks.openForReading(source)
      defer { Darwin.close(input) }
      let output = try FileBlocks.create(destination)
      defer { Darwin.close(output) }
      try FileBlocks.read(input) { try FileBlocks.write($0, to: output) }
      guard try before == FileFingerprint(source) else { throw ArchiveError.editedFileChanged }
      try Quarantine.copy(from: source, to: destination)
    }
    var preserved: [FileAttributeKey: Any] = [:]
    for key in [FileAttributeKey.posixPermissions, .modificationDate, .creationDate] {
      if let value = attributes[key] { preserved[key] = value }
    }
    if type != .typeSymbolicLink {
      try manager.setAttributes(preserved, ofItemAtPath: destination.path)
    }
  }
}
