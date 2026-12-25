import Darwin
import Foundation

/// Имена объектов папки в том виде, в каком их видит движок.
enum DirectoryNames {
  /// Читает каталог через readdir: FileManager в macOS скрывает AppleDouble «._Имя», а движок
  /// видит их наравне с остальными файлами. Порядок не определён.
  static func list(_ path: String) throws -> [String] {
    guard let directory = opendir(path) else {
      throw CocoaError(
        errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown,
        userInfo: [NSFilePathErrorKey: path])
    }
    defer { closedir(directory) }
    var names: [String] = []
    while let entry = readdir(directory) {
      let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
        String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
      }
      if name != ".", name != ".." { names.append(name) }
    }
    return names
  }

  /// Имя файла, атрибуты которого хранит AppleDouble «._Имя»; nil для обычных имён.
  static func appleDoubleOwner(of name: String) -> String? {
    name.hasPrefix("._") && name.utf8.count > 2 ? String(name.dropFirst(2)) : nil
  }

  /// «.DS_Store» и его AppleDouble. Finder сам кладёт их в папки, которые просматривает,
  /// и временные папки программы он просматривает тоже.
  static func isFinderMetadata(_ name: String) -> Bool {
    name == ".DS_Store" || name == "._.DS_Store"
  }

  /// Объекты без AppleDouble-спутников. На томах без расширенных атрибутов (exFAT, SMB) система
  /// сама создаёт «._Имя» рядом с «Имя», сама же переносит и удаляет его вместе с файлом.
  static func listWithoutCompanions(_ path: String) throws -> [String] {
    let names = try list(path)
    let present = Set(names)
    return names.filter { name in
      appleDoubleOwner(of: name).map { !present.contains($0) } ?? true
    }
  }
}
