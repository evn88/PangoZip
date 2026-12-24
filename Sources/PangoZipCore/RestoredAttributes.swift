import Darwin
import Foundation

/// Даты и права, которые возвращаются извлечённому файлу.
///
/// Записываются одним системным вызовом: `FileManager.setAttributes` делает для каждого файла
/// несколько, и на десятках тысяч мелких файлов это занимало бы секунды.
struct RestoredAttributes {
  let created: Date?
  let modified: Date?
  let permissions: Int?

  func apply(to path: String) throws {
    var list = attrlist()
    list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    // Значения идут в буфере подряд в порядке возрастания битов в `commonattr`.
    var buffer: [UInt8] = []
    if let created {
      list.commonattr |= attrgroup_t(ATTR_CMN_CRTIME)
      withUnsafeBytes(of: Self.timespec(created)) { buffer.append(contentsOf: $0) }
    }
    if let modified {
      list.commonattr |= attrgroup_t(ATTR_CMN_MODTIME)
      withUnsafeBytes(of: Self.timespec(modified)) { buffer.append(contentsOf: $0) }
    }
    if let permissions {
      list.commonattr |= attrgroup_t(ATTR_CMN_ACCESSMASK)
      withUnsafeBytes(of: UInt32(permissions)) { buffer.append(contentsOf: $0) }
    }
    guard !buffer.isEmpty else { return }
    let result = buffer.withUnsafeMutableBytes {
      setattrlist(path, &list, $0.baseAddress!, $0.count, UInt32(FSOPT_NOFOLLOW))
    }
    if result != 0 { try applySeparately(to: path) }
  }

  /// Сетевые диски и exFAT принимают не все поля сразу.
  private func applySeparately(to path: String) throws {
    var attributes: [FileAttributeKey: Any] = [:]
    attributes[.creationDate] = created
    attributes[.modificationDate] = modified
    attributes[.posixPermissions] = permissions
    try FileManager.default.setAttributes(attributes, ofItemAtPath: path)
  }

  private static func timespec(_ date: Date) -> Darwin.timespec {
    let seconds = date.timeIntervalSince1970.rounded(.down)
    let nanoseconds = (date.timeIntervalSince1970 - seconds) * 1_000_000_000
    return Darwin.timespec(tv_sec: Int(seconds), tv_nsec: Int(nanoseconds))
  }
}
