import Darwin
import Foundation

/// Последовательное чтение и запись файлов одним переиспользуемым буфером.
/// `FileHandle` создаёт новый объект на каждый блок и освобождает его только вместе с пулом
/// autorelease: в длинном цикле без приостановок память росла бы вместе с размером файла.
enum FileBlocks {
  static let size = 1024 * 1024

  /// Открывает обычный файл только на чтение, не следуя ссылке.
  static func openForReading(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw lastError() }
    return descriptor
  }

  /// Создаёт новый файл; существующий объект под этим именем не перезаписывается.
  static func create(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw lastError() }
    return descriptor
  }

  /// Передаёт содержимое файла блоками; между блоками проверяется отмена задачи.
  static func read(_ descriptor: Int32, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16_384)
    defer { buffer.deallocate() }
    while true {
      try Task.checkCancellation()
      let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
      if count < 0 {
        if errno == EINTR { continue }
        throw lastError()
      }
      if count == 0 { return }
      try body(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
    }
  }

  /// Записывает весь блок, продолжая после частичной записи.
  static func write(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
    var offset = 0
    while offset < bytes.count {
      let count = Darwin.write(
        descriptor, bytes.baseAddress.map { $0 + offset }, bytes.count - offset)
      if count < 0 {
        if errno == EINTR { continue }
        throw lastError()
      }
      offset += count
    }
  }

  private static func lastError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
