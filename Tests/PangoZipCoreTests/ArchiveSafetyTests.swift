import XCTest

@testable import PangoZipCore

final class ArchiveSafetyTests: XCTestCase {
  /// Проверяет отказ для путей, которые могут вывести распаковку за безопасный каталог.
  func testRejectsTraversalAbsolutePathsAndAmbiguousNames() {
    for path in [
      "../escape", "/tmp/escape", "C:/escape", "c:escape", "safe/../escape", "a\\b", "a//b",
      "./file",
    ] {
      XCTAssertThrowsError(
        try ArchiveListing.parse("Path = \(path)\nFolder = -\nSize = 1\n\n"), path)
    }
    XCTAssertThrowsError(
      try ArchiveListing.parse("Path = file\nSize = 1\n\nPath = file\nSize = 2\n\n"))
    XCTAssertThrowsError(try ArchiveListing.parse("Path = file\nSize = -1\n\n"))
    XCTAssertThrowsError(try ArchiveListing.parse("Path = line\nbreak.txt\nSize = 1\n\n"))
  }

  /// Двоеточие вне буквы диска — обычный символ имени: так macOS хранит «/» из Finder.
  func testAcceptsColonsOutsideWindowsDriveLetters() throws {
    for path in ["Moj m:tel.ipa", "Apps/Moj m:tel 2.9.3.ipa", "10:30", "ab:c", "Я:файл"] {
      XCTAssertNoThrow(try ArchiveListing.validatePath(path), path)
    }
  }

  /// Составные эмодзи и персидские слова содержат невидимые соединители: это обычные имена.
  /// Знаки, которые меняют направление текста и подделывают расширение, запрещены.
  func testAcceptsJoinersAndRejectsDirectionOverrides() {
    for path in ["Семья 👨‍👩‍👧.txt", "می\u{200C}خواهم.txt", "soft\u{AD}hyphen", "папка/…"] {
      XCTAssertNoThrow(try ArchiveListing.validatePath(path), path)
    }
    for path in [
      "photo\u{202E}gpj.exe", "a\u{2066}b", "bell\u{7}", "next\u{85}line", "tab\t", "a/", "/", "",
      "a/./b", "a/..", String(repeating: "a/", count: 128) + "a",
    ] {
      XCTAssertThrowsError(try ArchiveListing.validatePath(path), path)
    }
  }

  /// Finder хранит значок папки в файле «Icon\r»: это единственное имя с управляющим символом.
  func testAcceptsOnlyFolderIconAmongNamesWithCarriageReturn() throws {
    for path in ["Icon\r", "docs/Icon\r", "__MACOSX/docs/._Icon\r", "Icon\r/file"] {
      XCTAssertNoThrow(try ArchiveListing.validatePath(path), path)
    }
    for path in ["\r", "Icon\r\r", "MyIcon\r", "docs/Icon\r.txt", "a\r", "Ico\rn", "icon\r"] {
      XCTAssertThrowsError(try ArchiveListing.validatePath(path), path)
    }
    let entries = try ArchiveListing.parse(
      "Path = docs/Icon\r\nSize = 0\n\nPath = docs/Icon\nSize = 1\n\n")
    XCTAssertEqual(entries.map(\.path), ["docs/Icon\r", "docs/Icon"])
  }

  /// Проверяет, что пустые поля ссылки не превращают обычный TAR-файл в ссылку.
  func testTarRegularFileWithEmptyLinkMetadataIsPreviewable() throws {
    let entries = try ArchiveListing.parse(
      "Path = readme.txt\nFolder = -\nSize = 5\nMode = -rw-r--r--\nSymbolic Link = \nHard Link = \n\n"
    )
    XCTAssertFalse(try XCTUnwrap(entries.first).isSymbolicLink)
  }

  /// Проверяет распознавание символических ссылок без перехода по ним.
  func testRecognizesSymbolicLinksWithoutFollowingThem() throws {
    let entries = try ArchiveListing.parse(
      "Path = link\nSize = 6\nAttributes = A lrwxrwxrwx\nSymbolic Link = target\n\n")
    XCTAssertTrue(entries.first?.isSymbolicLink == true)
  }
}
