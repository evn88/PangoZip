import Foundation
import XCTest

@testable import PangoZipCore

/// Ручные замеры: `PANGOZIP_BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter
/// PerformanceTests`. Каждый замер печатает строку «BENCH: название секунды»; порогов нет, потому
/// что время зависит от машины. `PANGOZIP_BENCHMARK_MB` задаёт объём больших архивов.
final class PerformanceTests: XCTestCase, @unchecked Sendable {
  private let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Engine/7zz")

  override func setUpWithError() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["PANGOZIP_BENCHMARK"] == "1",
      "PANGOZIP_BENCHMARK не задан")
  }

  /// Разбор списка на пределе размера: 100 000 записей с датами в нескольких сотнях папок.
  func testListingOfHundredThousandEntries() throws {
    var text = ""
    for index in 0..<100_000 {
      let minute = index % 60
      let hour = index / 60 % 24
      text += """
        Path = Project/module-\(index % 400)/Some longer file name \(index).swift
        Folder = -
        Size = \(index)
        Packed Size = \(index / 2)
        Modified = 2026-0\(1 + index % 9)-1\(index % 10) \(hour / 10)\(hour % 10):\(minute / 10)\(minute % 10):07.1234567
        Created = 2026-01-02 03:04:05
        Attributes = A -rw-r--r--
        Encrypted = -
        CRC = 3610A686
        Method = Deflate
        Characteristics = UT:MA:1 ux : Descriptor
        Host OS = Unix
        Version = 20


        """
    }
    let entries = try report("listing parse 100k") { try ArchiveListing.parse(text) }
    _ = try report("listing tree 100k") { try ArchiveListing.tree(from: entries) }
  }

  /// Большие файлы: полное извлечение, выгрузка одного файла и добавление в готовый архив.
  func testLargeArchiveOperations() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let megabytes =
      ProcessInfo.processInfo.environment["PANGOZIP_BENCHMARK_MB"].flatMap(Int.init) ?? 1024
    let input = root.appendingPathComponent("Input")
    try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
    try writeMixedFile(input.appendingPathComponent("large.bin"), megabytes: megabytes)
    try Data("small".utf8).write(to: input.appendingPathComponent("small.txt"))
    let added = root.appendingPathComponent("added.txt")
    try Data("added".utf8).write(to: added)
    for (format, level) in [("zip", "1"), ("7z", "1")] {
      let archive = root.appendingPathComponent("large." + format)
      try run(["a", "-mx" + level, archive.path, "Input"], in: root)
      let service = ArchiveService(executableURL: engine)
      let name = "\(format) \(megabytes) MB"
      let output = try await report("extract \(name)") { try await service.extractArchive(archive) }
      try FileManager.default.removeItem(at: output)
      let session = try await service.open(archive)
      let small = try await report("export small file \(name)") {
        try await service.exportItem(
          "Input/small.txt", from: session, to: root.appendingPathComponent("small-out.txt"))
      }
      try FileManager.default.removeItem(at: small)
      _ = try await report("add small file \(name)") { try await service.add([added], to: session) }
      await service.cleanup()
      try FileManager.default.removeItem(at: archive)
    }
  }

  /// Много мелких файлов: извлечение, выгрузка большой выборки и контрольные суммы папки.
  func testManySmallFiles() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("Input")
    for folder in 0..<100 {
      let directory = input.appendingPathComponent("folder-\(folder)")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      for file in 0..<200 {
        try Data("content \(folder) \(file)".utf8).write(
          to: directory.appendingPathComponent("file-\(file).txt"))
      }
    }
    let archive = root.appendingPathComponent("many.7z")
    try run(["a", archive.path, "Input"], in: root)
    let service = ArchiveService(executableURL: engine)
    let output = try await report("extract 20k files") { try await service.extractArchive(archive) }
    try FileManager.default.removeItem(at: output)
    let session = try await report("open 20k files") { try await service.open(archive) }
    let selection = session.entries.filter { !$0.isDirectory }.map(\.path)
    let destination = root.appendingPathComponent("selection")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let half = Array(selection.prefix(4_000))
    _ = try await report("export selection of 4k files") {
      try await service.exportSelection(half, from: session, to: destination)
    }
    let few = Array(selection.prefix(200))
    _ = try await report("checksums of 200 files") {
      try await service.checksums(of: few, in: session)
    }
    await service.cleanup()
  }

  /// Десятки тысяч файлов в одной папке: движок ищет имя каждой записи среди переданных ему.
  func testFlatFolder() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("Input")
    try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
    for file in 0..<40_000 {
      try Data("\(file)".utf8).write(to: input.appendingPathComponent("photo-\(file).txt"))
    }
    let archive = root.appendingPathComponent("flat.zip")
    try run(["a", "-mx1", archive.path, "Input"], in: root)
    let service = ArchiveService(executableURL: engine)
    _ = try await report("extract 40k files of one folder") {
      try await service.extractArchive(archive)
    }
    let session = try await service.open(archive)
    _ = try await report("delete folder of 40k files") {
      try await service.delete(["Input"], from: session)
    }
    await service.cleanup()
  }

  private func report<Value>(_ name: String, _ work: () throws -> Value) rethrows -> Value {
    let started = ProcessInfo.processInfo.systemUptime
    let value = try work()
    print(
      String(format: "BENCH: %@ %.3f", name, ProcessInfo.processInfo.systemUptime - started))
    return value
  }

  private func report<Value: Sendable>(
    _ name: String, _ work: () async throws -> Value
  ) async rethrows -> Value {
    let started = ProcessInfo.processInfo.systemUptime
    let value = try await work()
    print(
      String(format: "BENCH: %@ %.3f", name, ProcessInfo.processInfo.systemUptime - started))
    return value
  }

  /// Половина данных сжимается, половина нет: так ведут себя обычные папки пользователя.
  private func writeMixedFile(_ url: URL, megabytes: Int) throws {
    _ = FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    var generator = SystemRandomNumberGenerator()
    for index in 0..<megabytes {
      var words = [UInt64](repeating: UInt64(index), count: 131_072)
      if index.isMultiple(of: 2) {
        for position in words.indices { words[position] = generator.next() }
      }
      try handle.write(contentsOf: words.withUnsafeBytes { Data($0) })
    }
  }

  private func makeDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "pangozip-bench-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func run(_ arguments: [String], in directory: URL) throws {
    let process = Process()
    process.executableURL = engine
    process.currentDirectoryURL = directory
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }
}
