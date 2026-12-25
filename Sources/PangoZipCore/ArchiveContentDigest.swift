import CryptoKit
import Darwin
import Foundation

/// SHA256 нужен только для новых версий и Undo: системное касание ctime не означает изменение данных.
enum ArchiveContentDigest {
  /// Читает вне actor; отмена передаётся потоковому чтению и дожидается закрытия файла.
  static func hash(_ url: URL) async throws -> Data {
    try await BlockingWork.run {
      let before = try FileFingerprint(url)
      guard before.type == .typeRegular else { throw ArchiveError.invalidArchive }
      let input = try FileBlocks.openForReading(url)
      defer { Darwin.close(input) }
      var hash = SHA256()
      try FileBlocks.read(input) { hash.update(bufferPointer: $0) }
      guard try before == FileFingerprint(url) else { throw ArchiveError.archiveChanged }
      return Data(hash.finalize())
    }
  }

  /// Только ctime разрешено перепроверить по данным; замена inode, размера или mtime остаётся конфликтом.
  static func validate(_ url: URL, fingerprint: FileFingerprint, digest: Data?) async throws
    -> FileFingerprint
  {
    let observed = try FileFingerprint(url)
    if observed == fingerprint { return observed }
    guard let digest, observed.inode == fingerprint.inode, observed.size == fingerprint.size,
      observed.modified == fingerprint.modified, observed.type == fingerprint.type
    else { throw ArchiveError.archiveChanged }
    guard try await hash(url) == digest, try observed == FileFingerprint(url) else {
      throw ArchiveError.archiveChanged
    }
    return observed
  }
}
