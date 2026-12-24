import Foundation

public enum ArchiveListing {
  /// Разбирает записи технического списка 7zz и отклоняет неоднозначные поля, пути и дубликаты.
  public static func parse(_ output: String) throws -> [ArchiveEntry] {
    var output = output
    return try output.withUTF8 { try ListingParser.parse($0) }
  }

  /// Разрешает только относительный путь без пустых компонентов, переходов и управляющих символов.
  /// Двоеточие допустимо: так macOS хранит «/», набранный в имени в Finder («m/tel» → «m:tel»),
  /// и разделителем пути в POSIX оно не является. Запрещены только пути, начинающиеся с буквы
  /// диска Windows («C:…»), и обратный слеш: архивы из Windows используют его как разделитель,
  /// и при распаковке он мог бы стать переходом между папками.
  /// Из управляющих символов разрешён один: возврат каретки в «Icon\r», файле со значком папки.
  public static func validatePath(_ path: String) throws {
    var path = path
    guard path.withUTF8(isSafe) else { throw ArchiveError.unsafePath }
  }

  private static func isSafe(_ path: UnsafeBufferPointer<UInt8>) -> Bool {
    // Буква диска: любая латинская буква и двоеточие сразу за ней.
    if path.count >= 2, path[1] == 0x3A, (path[0] | 0x20) >= 0x61, (path[0] | 0x20) <= 0x7A {
      return false
    }
    var components = 1
    var length = 0
    var dots = 0
    var isASCII = true
    /// Пустой компонент, «.» и «..» запрещены.
    func isComplete() -> Bool { length > 0 && !(length <= 2 && dots == length) }
    for (index, byte) in path.enumerated() {
      switch byte {
      case 0x2F:
        guard isComplete() else { return false }
        components += 1
        length = 0
        dots = 0
        continue
      case 0x0D where endsFolderIcon(path, nameLength: length, at: index): break
      case 0x5C, 0x00...0x1F, 0x7F: return false
      case 0x2E: dots += 1
      case 0x80...: isASCII = false
      default: break
      }
      length += 1
    }
    guard isComplete(), components <= 128 else { return false }
    return isASCII
      || !String(decoding: path, as: UTF8.self).unicodeScalars.contains(where: isUnsafe)
  }

  /// Finder хранит значок папки в файле с именем «Icon\r», а его атрибуты — в «._Icon\r».
  private static func endsFolderIcon(
    _ path: UnsafeBufferPointer<UInt8>, nameLength: Int, at index: Int
  ) -> Bool {
    guard index + 1 == path.count || path[index + 1] == 0x2F else { return false }
    let name = path[index - nameLength..<index]
    return name.elementsEqual("Icon".utf8) || name.elementsEqual("._Icon".utf8)
  }

  /// Управляющие символы C1 и знаки, меняющие направление текста: с ними «gpj.exe» выглядит как
  /// «exe.jpg». Остальные невидимые знаки безобидны: соединитель U+200D входит в составные эмодзи,
  /// U+200C — в обычные персидские слова.
  private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x80...0x9F, 0x202A...0x202E, 0x2066...0x2069: true
    default: false
    }
  }
}
