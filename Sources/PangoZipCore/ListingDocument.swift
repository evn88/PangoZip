import Foundation

/// Вывод `7zz l -slt`: сведения об архиве в заголовке и записи после черты.
struct ListingDocument: Sendable {
  let format: String
  let isMultipart: Bool
  let volumeCount: Int
  /// Перед архивом есть посторонние данные, например программа самораспаковки.
  let hasStub: Bool
  /// Поля записей. Отображается с диска: список большого архива занимает сотни мегабайт.
  let body: Data

  init(contentsOf url: URL) throws {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard let boundary = data.range(of: Data("\n----------\n".utf8)),
      let header = String(data: data[..<boundary.lowerBound], encoding: .utf8)
    else { throw ArchiveError.malformedListing }
    let lines = header.components(separatedBy: "\n")
    func value(_ name: String) -> String? {
      lines.first { $0.hasPrefix(name + " = ") }.map { String($0.dropFirst(name.count + 3)) }
    }
    format = value("Type")?.lowercased() ?? "unknown"
    volumeCount = value("Volumes").flatMap { Int($0) } ?? 1
    isMultipart = lines.contains {
      $0 == "Multivolume = +" || $0 == "Is Volume = +"
        || ($0.hasPrefix("Volumes = ") && $0 != "Volumes = 1")
    }
    hasStub = lines.contains { $0.hasPrefix("Offset = ") && $0 != "Offset = 0" }
    body = data[boundary.upperBound...]
  }
}

/// Прочитанный список архива во всех видах, которые нужны операциям.
struct ArchiveContents: Sendable {
  let entries: [ArchiveEntry]
  let index: [String: ArchiveEntry]
  let roots: [ArchiveNode]

  init(entries: [ArchiveEntry], index: [String: ArchiveEntry], roots: [ArchiveNode]) {
    self.entries = entries
    self.index = index
    self.roots = roots
  }

  init(listing: Data) throws {
    entries = try listing.withUnsafeBytes {
      try ListingParser.parse($0.bindMemory(to: UInt8.self))
    }
    roots = try ArchiveListing.tree(from: entries)
    index = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
  }
}
