import Foundation

extension ArchiveService {
  /// Читает список архива. Разбор больших списков идёт вне исполнителя actor.
  func readArchive(_ url: URL, password: String, in directory: URL) async throws
    -> Descriptor
  {
    let listing = directory.appendingPathComponent(UUID().uuidString + ".listing")
    defer { try? FileManager.default.removeItem(at: listing) }
    let secret = try EnginePassword.reading(password)
    try await runner().run(
      // «-spd» нужен и здесь: имя архива «a*.zip» иначе стало бы маской для соседних файлов.
      arguments: ["l", "-slt", "-spd", "-sccUTF-8"] + secret.arguments + ["--", url.path],
      input: secret.input, outputURL: listing, limit: Self.listingLimit)
    let document = try ListingDocument(contentsOf: listing)
    var body = document.body
    if Self.streamFormats.contains(document.format) {
      var text = Self.namedStreamListing(
        String(decoding: body, as: UTF8.self), format: document.format, url: url)
      if Self.hasUnknownStreamSize(text, format: document.format) {
        let size = try await measureStream(url, password: secret, in: directory)
        text = text.components(separatedBy: "\n")
          .map { $0 == "Size = " ? "Size = \(size)" : $0 }.joined(separator: "\n")
      }
      body = Data(text.utf8)
    }
    let contents = try await BlockingWork.run { [body] in try ArchiveContents(listing: body) }
    return Descriptor(
      format: document.format,
      canModify: ["zip", "7z", "tar"].contains(document.format) && !document.isMultipart
        && !document.hasStub,
      isMultipart: document.isMultipart, volumeCount: document.volumeCount, contents: contents)
  }

  /// Для ZIP с именами в старой кодировке пишет в папку сеанса копию с именами в UTF-8.
  /// nil — исправлять нечего либо архив устроен сложнее, чем умеет `ZipNameRepair`.
  static func repairNames(
    of url: URL, in directory: URL, preferred: ArchiveNameEncoding?
  ) throws -> (url: URL, encoding: ArchiveNameEncoding)? {
    guard let names = ZipNameRepair.legacyNames(in: url),
      let encoding = preferred ?? ArchiveNameEncoding.detect(names)
    else { return nil }
    let copy = directory.appendingPathComponent("names-" + UUID().uuidString + ".zip")
    do {
      try ZipNameRepair.rewrite(url, to: copy, using: encoding)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Имена не укладываются в выбранную кодировку: архив открывается как есть.
      try? FileManager.default.removeItem(at: copy)
      return nil
    }
    return (copy, encoding)
  }

  /// bzip2 и zstd часто не хранят исходный размер: 7zz узнаёт его только полной проверкой потока.
  func measureStream(_ url: URL, password: EnginePassword, in directory: URL) async throws
    -> UInt64
  {
    let output = directory.appendingPathComponent(UUID().uuidString + ".test")
    defer { try? FileManager.default.removeItem(at: output) }
    try await runner().run(
      arguments: ["t", "-spd", "-bsp0", "-bso1", "-sccUTF-8"] + password.arguments + [
        "--", url.path,
      ],
      input: password.input, outputURL: output, limit: 1024 * 1024)
    guard let report = String(data: try Data(contentsOf: output), encoding: .utf8),
      let size = Self.testedStreamSize(report)
    else { throw ArchiveError.malformedListing }
    return size
  }

  /// xz, bzip2, zstd и lzma не хранят имя файла: 7zz выводит его из имени архива, список — нет.
  static func namedStreamListing(_ body: String, format: String, url: URL) -> String {
    guard streamFormats.contains(format),
      !body.hasPrefix("Path = "), !body.contains("\nPath = ")
    else { return body }
    let stem = url.deletingPathExtension().lastPathComponent
    let isShortTar = ["txz", "tbz", "tbz2", "tzst", "tlz"].contains(url.pathExtension.lowercased())
    let name = stem.isEmpty ? url.lastPathComponent : stem + (isShortTar ? ".tar" : "")
    return "Path = " + name + "\n" + body
  }

  /// Однофайловый поток без поля размера нельзя проверить при извлечении, пока размер не известен.
  static func hasUnknownStreamSize(_ body: String, format: String) -> Bool {
    streamFormats.contains(format)
      && (body.hasPrefix("Size = \n") || body.contains("\nSize = \n"))
  }

  /// Берёт итоговый распакованный размер из отчёта `7zz t` (строка «Size: N» после проверки).
  static func testedStreamSize(_ report: String) -> UInt64? {
    report.components(separatedBy: "\n").last { $0.hasPrefix("Size:") }
      .flatMap { UInt64($0.dropFirst(5).trimmingCharacters(in: .whitespaces)) }
  }

  /// Список на миллион файлов занимает около полугигабайта.
  static let listingLimit: UInt64 = 1024 * 1024 * 1024

  /// Форматы одного сжатого потока без списка файлов.
  static let streamFormats: Set<String> = ["xz", "bzip2", "zstd", "lzma"]
}
