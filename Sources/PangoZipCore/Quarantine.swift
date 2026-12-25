import Darwin
import Foundation

/// Метка карантина macOS. Значение читается один раз и применяется к любому числу файлов.
struct Quarantine: Sendable {
  private static let name = "com.apple.quarantine"
  private let value: [UInt8]

  /// Читает метку без перехода по ссылкам; nil означает, что у источника её нет.
  init?(of source: URL) throws {
    let count = getxattr(source.path, Self.name, nil, 0, 0, XATTR_NOFOLLOW)
    if count < 0 {
      guard errno == ENOATTR || errno == ENOTSUP else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      return nil
    }
    guard count <= 65_536 else { throw ArchiveError.outputLimit }
    var data = [UInt8](repeating: 0, count: count)
    let readCount = data.withUnsafeMutableBytes {
      getxattr(source.path, Self.name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard readCount == count else { throw ArchiveError.archiveChanged }
    value = data
  }

  /// Записывает метку, не следуя ссылке.
  func apply(to path: String) throws {
    let result = value.withUnsafeBytes {
      setxattr(path, Self.name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  /// Переносит метку с одного файла на другой; отсутствие метки у источника допустимо.
  static func copy(from source: URL, to destination: URL) throws {
    try Quarantine(of: source)?.apply(to: destination.path)
  }
}
