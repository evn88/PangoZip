import Darwin
import XCTest

@testable import PangoZipCore

final class ArchiveBatchExtractionTests: XCTestCase, @unchecked Sendable {
  private let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Engine/7zz")

  /// Один запуск извлекает много выбранных файлов и не захватывает соседние записи или wildcard.
  func testSelectionUsesOneExtractionProcessAndLiteralNames() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wrapper = try countingEngine(in: root)
    let service = ArchiveService(executableURL: wrapper)
    let session = try await service.open(root.appendingPathComponent("sample.7z"))
    let results = try await service.exportSelection(
      ["docs", "a*.txt"], from: session, to: root.appendingPathComponent("output"))
    XCTAssertEqual(results.map(\.lastPathComponent), ["a*.txt", "docs"])
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "x\n")
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: results[1].path).count, 41)
    XCTAssertEqual(try Data(contentsOf: results[1].appendingPathComponent("file17")), Data([17]))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("output/abc.txt").path))
    await service.cleanup()
  }

  /// Полная распаковка тоже использует один процесс и сохраняет quarantine на каждом файле.
  func testWholeArchiveUsesOneExtractionProcessAndPreservesQuarantine() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("sample.7z")
    let quarantine = Data("0083;12345678;Test;".utf8)
    try quarantine.withUnsafeBytes {
      guard setxattr(archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) == 0
      else {
        throw POSIXError(.EIO)
      }
    }
    let service = ArchiveService(executableURL: try countingEngine(in: root))
    let output = try await service.extractArchive(archive)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "x\n")
    let file = output.appendingPathComponent("docs/file17")
    var data = Data(count: quarantine.count)
    let count = data.withUnsafeMutableBytes {
      getxattr(file.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
    }
    XCTAssertEqual(count, quarantine.count)
    XCTAssertEqual(data, quarantine)
    await service.cleanup()
  }

  /// Ссылки и превышение общего лимита отклоняются до запуска извлечения всей выборки.
  func testSelectionPreflightRejectsLinksAndAggregateLimitBeforePublishing() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(
      atPath: root.appendingPathComponent("link").path, withDestinationPath: "docs/file0")
    try run(engine, arguments: ["a", "-snl", "links.7z", "docs", "link"], in: root)
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(root.appendingPathComponent("links.7z"))
    do {
      _ = try await service.exportSelection(
        ["docs", "link"], from: session, to: root.appendingPathComponent("output"))
      XCTFail("Expected unsupported link")
    } catch { XCTAssertEqual(error as? ArchiveError, .unsupportedExtraction) }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("output").path),
      [])
    let safeSession = try await service.open(root.appendingPathComponent("sample.7z"))
    do {
      _ = try await service.exportSelection(
        ["docs", "a*.txt"], from: safeSession, to: root.appendingPathComponent("output"),
        maximumBytes: 40)
      XCTFail("Expected aggregate limit")
    } catch { XCTAssertEqual(error as? ArchiveError, .outputLimit) }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("output").path),
      [])
    let results = try await service.exportSelection(
      ["docs"], from: session, to: root.appendingPathComponent("output"))
    XCTAssertEqual(results.map(\.lastPathComponent), ["docs"])
    XCTAssertEqual(try Data(contentsOf: results[0].appendingPathComponent("file17")), Data([17]))
    await service.cleanup()
  }

  /// Неоднозначные регистром папки и traversal в реальном ZIP не доходят до публикации.
  func testMalformedPathsAndCaseCollisionsNeverPublish() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let service = ArchiveService(executableURL: engine)
    let fixtures: [(String, String, ArchiveError)] = [
      (
        "collision.zip",
        "UEsDBBQAAAAAAAAAIVAAAAAAAAAAAAAAAAAIAAAARG9jcy9vbmVQSwMEFAAAAAAAAAAhUAAAAAAAAAAAAAAAAAgAAABkb2NzL3R3b1BLAQIUAxQAAAAAAAAAIVAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAACAAQAAAABEb2NzL29uZVBLAQIUAxQAAAAAAAAAIVAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAACAASYAAABkb2NzL3R3b1BLBQYAAAAAAgACAGwAAABMAAAAAAA=",
        .duplicatePath
      ),
      (
        "traversal.zip",
        "UEsDBBQAAAAAAAAAIVAAAAAAAAAAAAAAAAAJAAAALi4vZXNjYXBlUEsBAhQDFAAAAAAAAAAhUAAAAAAAAAAAAAAAAAkAAAAAAAAAAAAAAIABAAAAAC4uL2VzY2FwZVBLBQYAAAAAAQABADcAAAAnAAAAAAA=",
        .unsafePath
      ),
    ]
    for (name, bytes, expected) in fixtures {
      let archive = root.appendingPathComponent(name)
      try XCTUnwrap(Data(base64Encoded: bytes)).write(to: archive)
      do {
        _ = try await service.extractArchive(
          archive, directory: root.appendingPathComponent("output"))
        XCTFail("Expected unsafe archive")
      } catch { XCTAssertEqual(error as? ArchiveError, expected) }
    }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("output").path),
      [])
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path))
    await service.cleanup()
  }

  /// ZIP и TAR используют тот же manifest, включая пустые каталоги и точный подкаталог.
  func testBatchExportSupportsZipAndTar() async throws {
    for format in ["zip", "tar"] {
      let root = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let archive = root.appendingPathComponent("sample." + format)
      try run(engine, arguments: ["a", archive.path, "docs"], in: root)
      let service = ArchiveService(executableURL: engine)
      let session = try await service.open(archive)
      let result = try await service.exportItem(
        "docs", from: session, to: root.appendingPathComponent("output/tree"))
      XCTAssertEqual(try Data(contentsOf: result.appendingPathComponent("file17")), Data([17]))
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: result.appendingPathComponent("empty").path))
      await service.cleanup()
    }
  }

  /// Нумерованные части читаются с места и извлекаются одним запуском x.
  func testNumericSplitArchiveExtractsInOneRun() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let payload = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0 &* 67) })
    try payload.write(to: root.appendingPathComponent("large.dat"))
    try run(
      engine, arguments: ["a", "-mx0", "-v1k", "split.7z", "docs", "large.dat"], in: root)
    let service = ArchiveService(executableURL: try countingEngine(in: root))
    let session = try await service.open(root.appendingPathComponent("split.7z.001"))
    XCTAssertFalse(session.canModify)
    let output = try await service.exportSelection(
      ["docs", "large.dat"], from: session, to: root.appendingPathComponent("output"))
    XCTAssertEqual(output.map(\.lastPathComponent), ["docs", "large.dat"])
    XCTAssertEqual(try Data(contentsOf: output[1]), payload)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "x\n")
    await service.cleanup()
  }

  /// Многотомный ZIP с частями .z01 тоже извлекается одним запуском: имена томов знает движок.
  func testSpannedZipExtractsInOneRun() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    var generator = SystemRandomNumberGenerator()
    let payload = Data((0..<200_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
    try payload.write(to: root.appendingPathComponent("large.dat"))
    try run(
      URL(fileURLWithPath: "/usr/bin/zip"),
      arguments: ["-q", "-r", "-s", "64k", "spanned.zip", "docs", "large.dat"], in: root)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("spanned.z01").path))
    let service = ArchiveService(executableURL: try countingEngine(in: root))
    let session = try await service.open(root.appendingPathComponent("spanned.zip"))
    XCTAssertFalse(session.canModify)
    let output = try await service.exportSelection(
      ["docs", "large.dat"], from: session, to: root.appendingPathComponent("output"))
    XCTAssertEqual(try Data(contentsOf: output[1]), payload)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8), "x\n")
    await service.cleanup()
  }

  /// Том, заменённый после открытия архива, не попадает в результат.
  func testChangedVolumeIsRejected() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try run(engine, arguments: ["a", "-mx0", "-v200b", "split.7z", "docs"], in: root)
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(root.appendingPathComponent("split.7z.001"))
    let last = try XCTUnwrap(
      try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasPrefix("split.7z.") }.max())
    try run(engine, arguments: ["a", "-mx0", "-v200b", "other.7z", "a*.txt"], in: root)
    try Data(contentsOf: root.appendingPathComponent("other.7z.001"))
      .write(to: root.appendingPathComponent(last))
    do {
      _ = try await service.exportSelection(
        ["docs"], from: session, to: root.appendingPathComponent("output"))
      XCTFail("Expected changed volume")
    } catch {}
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("output").path),
      [])
    await service.cleanup()
  }

  /// Повреждённый архив не оставляет файлов: контрольную сумму сверяет сама распаковка.
  func testDamagedArchivePublishesNothing() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let payload = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0 &* 67) })
    try payload.write(to: root.appendingPathComponent("large.dat"))
    try run(engine, arguments: ["a", "-mx0", "damaged.zip", "large.dat"], in: root)
    let archive = root.appendingPathComponent("damaged.zip")
    var bytes = try Data(contentsOf: archive)
    let offset = try XCTUnwrap(bytes.range(of: payload)).lowerBound + 4096
    bytes[offset] ^= 0xFF
    try bytes.write(to: archive)
    let service = ArchiveService(executableURL: engine)
    let output = root.appendingPathComponent("output")
    do {
      _ = try await service.extractArchive(archive, directory: output)
      XCTFail("Expected damaged archive")
    } catch { XCTAssertEqual(error as? ArchiveError, .invalidArchive) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    await service.cleanup()
  }

  /// Даты и права возвращаются файлам и папкам вместе и по отдельности.
  func testRestoredAttributesReachDisk() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let created = Date(timeIntervalSince1970: 1_000_000_000)
    let modified = Date(timeIntervalSince1970: 1_100_000_000)
    for name in ["docs/file0", "docs/empty"] {
      let path = root.appendingPathComponent(name).path
      try RestoredAttributes(created: created, modified: modified, permissions: 0o500)
        .apply(to: path)
      var values = try FileManager.default.attributesOfItem(atPath: path)
      XCTAssertEqual(values[.creationDate] as? Date, created)
      XCTAssertEqual(values[.modificationDate] as? Date, modified)
      XCTAssertEqual(values[.posixPermissions] as? Int, 0o500)
      try RestoredAttributes(created: nil, modified: nil, permissions: 0o750).apply(to: path)
      values = try FileManager.default.attributesOfItem(atPath: path)
      XCTAssertEqual(values[.modificationDate] as? Date, modified)
      XCTAssertEqual(values[.posixPermissions] as? Int, 0o750)
    }
  }

  /// Отмена после записи движком остаётся внутри staging и не публикует выбранные корни.
  func testCancellationAfterBatchOutputRemovesPrivateTransaction() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(root.appendingPathComponent("sample.7z"))
    let job = Task {
      try await service.exportSelection(
        ["docs", "a*.txt"], from: session, to: root.appendingPathComponent("output"),
        progress: { value in
          if value.phase == .extracting, (value.fraction ?? 0) > 0 {
            withUnsafeCurrentTask { $0?.cancel() }
          }
        })
    }
    do {
      _ = try await job.value
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("output").path),
      [])
    try await service.close(session)
  }

  /// Quarantine переносится и на архивные файлы без права записи, сохраняя исходные права.
  func testReadOnlyExtractedFileKeepsPermissionsAndQuarantine() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o444], ofItemAtPath: root.appendingPathComponent("docs/file17").path)
    let archive = root.appendingPathComponent("readonly.7z")
    try run(engine, arguments: ["a", archive.path, "docs/file17"], in: root)
    let quarantine = Data("0083;12345678;Test;".utf8)
    try quarantine.withUnsafeBytes {
      guard setxattr(archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) == 0
      else {
        throw POSIXError(.EIO)
      }
    }
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(archive)
    let output = try await service.exportItem(
      "docs", from: session, to: root.appendingPathComponent("output/tree"))
    XCTAssertEqual(
      getxattr(output.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), quarantine.count)
    let file = output.appendingPathComponent("file17")
    let permissions =
      try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
      as? NSNumber
    XCTAssertEqual(permissions?.intValue, 0o444)
    XCTAssertEqual(
      getxattr(file.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), quarantine.count)
    try await service.close(session)
  }

  /// Listfile сохраняет пробелы и кавычки буквально, не извлекая соседей с обрезанным именем.
  func testBatchListPreservesWhitespaceAndLiteralQuotes() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("names")
    let names = [
      " lead.txt", "lead.txt", "trail.txt ", "trail.txt",
      "\"quoted\"", "hello\"there", "\"start", "end\"", " dir / child ",
    ]
    for (index, name) in names.enumerated() {
      let url = input.appendingPathComponent(name)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("value-\(index)".utf8).write(to: url)
    }
    let archive = root.appendingPathComponent("names.zip")
    try run(engine, arguments: ["a", archive.path, "."], in: input)
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(archive)
    let destination = root.appendingPathComponent("output")
    let selected = names.filter { !["lead.txt", "trail.txt"].contains($0) }
    _ = try await service.exportSelection(selected, from: session, to: destination)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: destination.path).count, selected.count)
    for (index, name) in names.enumerated() where selected.contains(name) {
      let output = destination.appendingPathComponent(String(name.split(separator: "/").last!))
      XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "value-\(index)")
    }
    try await service.close(session)
  }

  /// Архивы Finder хранят атрибуты в «__MACOSX/._Имя», где самого «Имя» рядом нет. Такой файл
  /// извлекается наравне с остальными, а не считается пропавшим.
  func testFinderArchiveWithAppleDoubleEntriesExtracts() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("docs/file17")
    let value = Data("value".utf8)
    XCTAssertEqual(
      value.withUnsafeBytes {
        setxattr(file.path, "com.example.pangozip", $0.baseAddress, $0.count, 0, 0)
      }, 0)
    let archive = root.appendingPathComponent("finder.zip")
    try run(
      URL(fileURLWithPath: "/usr/bin/ditto"),
      arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", "docs", archive.path], in: root)
    let service = ArchiveService(executableURL: engine)
    let session = try await service.open(archive)
    XCTAssertTrue(session.entries.contains { $0.path == "__MACOSX/docs/._file17" })
    let output = try await service.extractArchive(
      archive, directory: root.appendingPathComponent("output"))
    XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("docs/file17")), Data([17]))
    // Система помечает происхождение новых файлов, и ditto пишет «._» также для соседей.
    XCTAssertTrue(
      try DirectoryNames.list(output.appendingPathComponent("__MACOSX/docs").path)
        .contains("._file17"))
    await service.cleanup()
  }

  /// Папка со своим значком содержит файл «Icon\r». Архив с ней открывается, распаковывается
  /// и меняется, хотя список имён для движка нельзя записать с таким именем построчно.
  func testFolderIconIsExtractedAddedAndDeleted() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let docs = root.appendingPathComponent("docs")
    try Data("icon".utf8).write(to: docs.appendingPathComponent("Icon\r"))
    try Data("plain".utf8).write(to: docs.appendingPathComponent("Icon"))
    let service = ArchiveService(executableURL: engine)
    for format in ["zip", "7z"] {
      let archive = try await service.createArchive(
        from: [docs], proposedURL: root.appendingPathComponent("icon." + format), format: format,
        options: CompressionOptions(format: format, excludesSystemFiles: false))
      var session = try await service.open(archive)
      XCTAssertTrue(session.entries.contains { $0.path == "docs/Icon\r" }, format)
      let output = try await service.extractArchive(
        archive, directory: root.appendingPathComponent("output")
      ).appendingPathComponent("docs")
      XCTAssertEqual(
        try Data(contentsOf: output.appendingPathComponent("Icon\r")), Data("icon".utf8), format)
      XCTAssertEqual(
        try Data(contentsOf: output.appendingPathComponent("Icon")), Data("plain".utf8), format)
      let exported = try await service.exportSelection(
        ["docs/Icon\r"], from: session, to: root.appendingPathComponent("output"))
      XCTAssertEqual(exported.map(\.lastPathComponent), ["Icon\r"], format)
      try FileManager.default.removeItem(at: XCTUnwrap(exported.first))
      session = try await service.delete(["docs/Icon\r"], from: session)
      XCTAssertFalse(session.entries.contains { $0.path == "docs/Icon\r" }, format)
      XCTAssertTrue(session.entries.contains { $0.path == "docs/Icon" }, format)
      try await service.close(session)
    }
    await service.cleanup()
  }

  /// «._Имя» рядом с заявленным файлом создаёт и сама система, поэтому он не мешает проверке;
  /// незаявленный файл и ссылка под таким именем по-прежнему отклоняются.
  func testManifestToleratesOnlyRegularAppleDoubleCompanions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let manifest = try ArchiveExtractionManifest(
      entries: [ArchiveEntry(path: "file", size: 1)], maximumBytes: 10)
    try Data("1".utf8).write(to: root.appendingPathComponent("file"))
    let companion = root.appendingPathComponent("._file")
    try Data("attributes".utf8).write(to: companion)
    XCTAssertEqual(try manifest.validate(root, complete: true), ["file"])
    try FileManager.default.removeItem(at: companion)
    try FileManager.default.createSymbolicLink(
      atPath: companion.path, withDestinationPath: "/etc/hosts")
    XCTAssertThrowsError(try manifest.validate(root, complete: true)) {
      XCTAssertEqual($0 as? ArchiveError, .unsupportedExtraction)
    }
    try FileManager.default.removeItem(at: companion)
    try Data("1".utf8).write(to: root.appendingPathComponent("._other"))
    XCTAssertThrowsError(try manifest.validate(root, complete: true)) {
      XCTAssertEqual($0 as? ArchiveError, .extractionMismatch)
    }
  }

  /// Finder кладёт «.DS_Store» и во временные папки: такой файл не мешает проверке и убирается
  /// перед публикацией, а «.DS_Store» из самого архива остаётся, даже если Finder его переписал.
  func testManifestToleratesFinderMetadata() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("docs")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("1".utf8).write(to: folder.appendingPathComponent("file"))
    let left = root.appendingPathComponent(".DS_Store")
    let archived = folder.appendingPathComponent(".DS_Store")
    try Data("finder".utf8).write(to: left)
    try Data("rewritten by finder".utf8).write(to: archived)
    let manifest = try ArchiveExtractionManifest(
      entries: [
        ArchiveEntry(path: "docs/file", size: 1), ArchiveEntry(path: "docs/.DS_Store", size: 2),
      ], maximumBytes: 10)
    let expected: Set<String> = ["docs", "docs/file", "docs/.DS_Store"]
    XCTAssertEqual(try manifest.validate(root, complete: false), expected)
    XCTAssertTrue(FileManager.default.fileExists(atPath: left.path))
    XCTAssertEqual(try manifest.validate(root, complete: true), expected)
    XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: archived.path))
    try FileManager.default.createSymbolicLink(
      atPath: left.path, withDestinationPath: "/etc/hosts")
    XCTAssertThrowsError(try manifest.validate(root, complete: true)) {
      XCTAssertEqual($0 as? ArchiveError, .unsupportedExtraction)
    }
  }

  /// Распаковка завершается, даже если Finder заглянул во временную папку, и чужой файл не
  /// считается вторым объектом в корне архива.
  func testExtractionIgnoresFinderMetadataInTemporaryFolder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let input = root.appendingPathComponent("docs")
    try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("text".utf8).write(to: input.appendingPathComponent("file.txt"))
    try run(engine, arguments: ["a", "sample.zip", "docs"], in: root)
    // Движок, после которого в корне и в папке остаётся по «.DS_Store».
    let script = root.appendingPathComponent("engine")
    try Data(
      """
      #!/bin/sh
      '\(engine.path)' "$@" || exit $?
      for argument in "$@"; do
        case "$argument" in
          -o*) for folder in "${argument#-o}" "${argument#-o}/docs"; do
            printf finder > "$folder/.DS_Store"
          done ;;
        esac
      done
      """.utf8
    ).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let service = ArchiveService(executableURL: script)
    let output = root.appendingPathComponent("output")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    let result = try await service.extractArchive(
      root.appendingPathComponent("sample.zip"), directory: output, smartExtraction: true)
    XCTAssertEqual(result.lastPathComponent, "docs")
    XCTAssertEqual(try DirectoryNames.list(output.path), ["docs"])
    XCTAssertEqual(try DirectoryNames.list(result.path), ["file.txt"])
    await service.cleanup()
  }

  /// Создаёт solid-архив с маленькими файлами, пустым каталогом и буквальным wildcard.
  private func fixture() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for path in ["docs/empty", "output"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    for index in 0..<40 {
      try Data([UInt8(index)]).write(to: root.appendingPathComponent("docs/file\(index)"))
    }
    try Data("literal".utf8).write(to: root.appendingPathComponent("a*.txt"))
    try Data("excluded".utf8).write(to: root.appendingPathComponent("abc.txt"))
    try run(engine, arguments: ["a", "-spd", "sample.7z", "docs", "a*.txt", "abc.txt"], in: root)
    return root
  }

  /// Shim использует execv напрямую, чтобы считать реальные запуски без оболочки.
  private func countingEngine(in root: URL) throws -> URL {
    let source = root.appendingPathComponent("engine.swift")
    let output = root.appendingPathComponent("engine")
    let sourceCode = """
      import Darwin
      import Foundation
      let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
      if CommandLine.arguments.dropFirst().first == "x" {
        let log = root.appendingPathComponent("calls")
        if !FileManager.default.fileExists(atPath: log.path) {
          FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("x\\n".utf8))
        try handle.close()
      }
      let args = [\(String(reflecting: engine.path))] + Array(CommandLine.arguments.dropFirst())
      let pointers = args.map { strdup($0) }
      pointers.withUnsafeBufferPointer { buffer in
        var terminated = Array(buffer) + [nil]
        terminated.withUnsafeMutableBufferPointer { execv(args[0], $0.baseAddress!) }
      }
      exit(127)
      """
    try Data(sourceCode.utf8).write(to: source)
    try run(
      URL(fileURLWithPath: "/usr/bin/xcrun"),
      arguments: ["swiftc", source.path, "-o", output.path], in: root)
    return output
  }

  /// Подготавливает фикстуры прямым запуском процесса.
  private func run(_ executable: URL, arguments: [String], in root: URL) throws {
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = root
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }
}
