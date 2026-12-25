import XCTest

@testable import PangoZipCore

final class ArchiveListingTests: XCTestCase {
  func testAdditionalMetadataPreservesTechnicalFieldsWithoutDuplicatingExistingValues() throws {
    let entry = try XCTUnwrap(
      ArchiveListing.parse(
        """
        Path = docs/link
        Size = 5
        Packed Size = 4
        Folder = -
        Created = 2026-10-09 08:00:00
        Modified = 2026-10-10 12:30:45
        Mode = lrwxrwxrwx
        User = alice
        Group = staff
        Encrypted = +
        CRC = ABCDEF12
        Method = LZMA2
        Accessed = 2026-10-11 10:20:30
        Attributes = A lrwxrwxrwx
        Host OS = Unix
        Version = 20
        Volume Index = 0
        Offset = 32
        Block = 0
        Symbolic Link = ../target
        Hard Link = docs/target
        Comment = note = value
        User ID = 501
        Group ID = 20
        Characteristics = UTF8
        Empty =
        Password = hidden

        """.replacingOccurrences(of: "Empty =\n", with: "Empty = \n")
      ).first)
    XCTAssertEqual(
      entry.additionalMetadata,
      [
        "Accessed": "2026-10-11 10:20:30", "Attributes": "A lrwxrwxrwx",
        "Host OS": "Unix", "Version": "20", "Volume Index": "0", "Offset": "32", "Block": "0",
        "Symbolic Link": "../target", "Hard Link": "docs/target", "Comment": "note = value",
        "User ID": "501", "Group ID": "20", "Characteristics": "UTF8",
      ])
    XCTAssertTrue(entry.isSymbolicLink)
    XCTAssertEqual(entry.owner, "alice")
    let roots = try ArchiveListing.tree(from: [entry])
    XCTAssertEqual(
      roots.first?.children?.first?.entry?.additionalMetadata, entry.additionalMetadata)
    XCTAssertEqual(roots.first?.entry?.additionalMetadata, [:])
    let missing = try XCTUnwrap(ArchiveListing.parse("Path = missing\nSize = 0\n\n").first)
    XCTAssertEqual(missing.additionalMetadata, [:])
  }

  func testPackedSizeIsNotInventedForMissingOrBlockBasedValues() throws {
    let entries = try ArchiveListing.parse(
      """
      Path = zip.txt
      Size = 100
      Packed Size = 45

      Path = solid-a.txt
      Size = 100
      Packed Size = 60
      Block = 0

      Path = solid-b.txt
      Size = 100
      Packed Size =
      Block = 0

      Path = empty.txt
      Size = 0
      Packed Size = 0

      Path = single-block.txt
      Size = 100
      Packed Size = 32
      Block = 1

      """.replacingOccurrences(of: "Packed Size =\n", with: "Packed Size = \n"))
    XCTAssertEqual(entries[0].packedSize, 45)
    XCTAssertNil(entries[1].packedSize)
    XCTAssertNil(entries[2].packedSize)
    XCTAssertEqual(entries[3].packedSize, 0)
    XCTAssertEqual(entries[4].packedSize, 32)
    // Доля общего блока делится по исходному размеру; у отдельных записей оценки нет.
    XCTAssertEqual(entries[1].estimatedPackedSize, 30)
    XCTAssertEqual(entries[2].estimatedPackedSize, 30)
    XCTAssertNil(entries[0].estimatedPackedSize)
    XCTAssertNil(entries[3].estimatedPackedSize)
    XCTAssertNil(entries[4].estimatedPackedSize)
  }

  func testSolidBlockShareFollowsFileSize() throws {
    let entries = try ArchiveListing.parse(
      """
      Path = big.txt
      Size = 300
      Packed Size = 100
      Block = 0

      Path = small.txt
      Size = 100
      Packed Size =
      Block = 0

      Path = unknown-a.txt
      Size = 100
      Packed Size =
      Block = 1

      Path = unknown-b.txt
      Size = 100
      Packed Size =
      Block = 1

      """.replacingOccurrences(of: "Packed Size =\n", with: "Packed Size = \n"))
    XCTAssertEqual(entries.map(\.estimatedPackedSize), [75, 25, nil, nil])
    XCTAssertTrue(entries.allSatisfy { $0.packedSize == nil })
  }

  /// Проверяет разбор Unicode-имён и восстановление каталогов, отсутствующих в листинге.
  func testReadsUnicodeNamesAndImplicitFoldersFromTechnicalListing() throws {
    let entries = try ArchiveListing.parse(
      """
      Path = docs/Привет = мир.txt
      Folder = -
      Size = 26
      Attributes =  -rw-r--r--

      Path = empty
      Folder = +
      Size = 0
      Attributes = D drwxr-xr-x

      """)
    XCTAssertEqual(entries.map(\.path), ["docs/Привет = мир.txt", "empty"])
    XCTAssertEqual(entries.first?.size, 26)
    XCTAssertTrue(entries.last?.isDirectory == true)
  }
  /// Проверяет сохранение имеющихся метаданных и отсутствие выдуманных значений.
  func testArchiveMetadataIsReadWithoutInventingMissingValues() throws {
    let entry = try XCTUnwrap(
      ArchiveListing.parse(
        "Path = docs/file.txt\nSize = 5\nMode = -rw-r-----\nModified = 2026-10-10 12:30:45.1234567\nCreated = 2026-10-09 08:00:00\nUser = alice\nGroup = staff\nEncrypted = +\nCRC = 3610A686\n\n"
      ).first)
    XCTAssertEqual(entry.permissions, "-rw-r-----")
    XCTAssertEqual(entry.owner, "alice")
    XCTAssertEqual(entry.group, "staff")
    XCTAssertNotNil(entry.modifiedAt)
    XCTAssertNotNil(entry.createdAt)
    XCTAssertTrue(entry.isEncrypted)
    XCTAssertEqual(entry.checksum, "3610A686")
    let missing = try XCTUnwrap(ArchiveListing.parse("Path = no-metadata\nSize = 0\n\n").first)
    XCTAssertNil(missing.owner)
    XCTAssertNil(missing.createdAt)
    XCTAssertNil(missing.permissions)
    XCTAssertNil(missing.packedSize)
  }

  /// Строки с CRLF, повторы полей и повреждённые имена разбираются однозначно.
  func testLineEndingsRepeatedFieldsAndBrokenNames() throws {
    let entries = try ArchiveListing.parse(
      "Path = a.txt\r\nSize = 1\r\n\r\nPath = b.txt\r\nSize = 2\r\n\r\nWarnings: 3\r\n")
    XCTAssertEqual(entries.map(\.path), ["a.txt", "b.txt"])
    XCTAssertEqual(entries.map(\.size), [1, 2])
    XCTAssertThrowsError(try ArchiveListing.parse("Path = a\nSize = 1\nSize = 1\n\n"))
    XCTAssertThrowsError(try ArchiveListing.parse("Path = a\nSize\n\n"))
    var broken = Data("Path = a".utf8)
    broken.append(0xFF)
    broken.append(Data("\nSize = 1\n\n".utf8))
    XCTAssertThrowsError(try ArchiveContents(listing: broken)) {
      XCTAssertEqual($0 as? ArchiveError, .malformedListing)
    }
  }

  /// Дополнительные поля соседних записей хранятся вместе, только пока действительно совпадают.
  func testAdditionalMetadataIsNotCarriedOverToTheNextEntry() throws {
    let entries = try ArchiveListing.parse(
      """
      Path = a
      Size = 1
      Host OS = Unix
      Block = 0

      Path = b
      Size = 1
      Host OS = Unix
      Block = 0

      Path = c
      Size = 1
      Host OS = Unix
      Block = 1

      Path = d
      Size = 1

      """)
    XCTAssertEqual(
      entries.map(\.additionalMetadata),
      [
        ["Host OS": "Unix", "Block": "0"], ["Host OS": "Unix", "Block": "0"],
        ["Host OS": "Unix", "Block": "1"], [:],
      ])
  }

  /// Секунды и смена минуты не теряются, хотя календарь вычисляется один раз на минуту.
  func testDatesMatchDateFormatter() throws {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let texts = [
      "2026-10-10 12:30:45", "2026-10-10 12:30:07", "2026-10-10 12:31:07", "2026-03-29 02:30:10",
      "1970-01-01 00:00:59", "1931-05-06 07:08:09", "2026-10-10 12:30:45",
    ]
    let text = texts.enumerated().map {
      "Path = \($0.offset)\nSize = 0\nModified = \($0.element).1234567\n\n"
    }.joined()
    XCTAssertEqual(
      try ArchiveListing.parse(text).map(\.modifiedAt), texts.map { formatter.date(from: $0) })
    XCTAssertNil(
      try ArchiveListing.parse("Path = a\nSize = 0\nModified = 2026-13-45 99:00:00\n\n")
        .first?.modifiedAt)
  }

  /// Папки без своих записей появляются в дереве; папки идут перед файлами, числа — по значению.
  func testTreeAddsMissingFoldersAndSortsLikeFinder() throws {
    let roots = try ArchiveListing.tree(from: [
      ArchiveEntry(path: "file 10"), ArchiveEntry(path: "file 2"),
      ArchiveEntry(path: "b/deep/x"), ArchiveEntry(path: "b", isDirectory: true),
      ArchiveEntry(path: "a", isDirectory: true),
    ])
    XCTAssertEqual(roots.map(\.path), ["a", "b", "file 2", "file 10"])
    XCTAssertEqual(roots[0].children, [])
    XCTAssertEqual(roots[1].children?.map(\.path), ["b/deep"])
    XCTAssertEqual(roots[1].children?.first?.entry?.isDirectory, true)
    XCTAssertEqual(roots[1].children?.first?.children?.map(\.name), ["x"])
    XCTAssertThrowsError(
      try ArchiveListing.tree(from: [ArchiveEntry(path: "a"), ArchiveEntry(path: "a/b")]))
    XCTAssertThrowsError(
      try ArchiveListing.tree(from: [ArchiveEntry(path: "a/b"), ArchiveEntry(path: "a")]))
  }

  /// Выбранная папка включает содержимое, а файл с похожим началом имени — нет.
  func testSelectionMatchesWholePathComponents() throws {
    let selection = PathSubtrees(["docs", "a/b"])
    for path in ["docs", "docs/x", "docs/x/y", "a/b", "a/b/c"] {
      XCTAssertTrue(selection.contains(path), path)
    }
    for path in ["docs2", "docs.txt", "a", "a/bc", "x/docs"] {
      XCTAssertFalse(selection.contains(path), path)
    }
    let entries = ["docs/x/1", "docs/2", "other"].map { ArchiveEntry(path: $0) }
    XCTAssertEqual(
      try ArchiveSelection.topLevelPaths(["docs/x", "docs", "other"], entries: entries),
      ["docs", "other"])
    XCTAssertThrowsError(try ArchiveSelection.topLevelPaths(["doc"], entries: entries))
  }
}
