import Foundation

public enum ArchiveSelection {
  /// Проверяет существование выбранных путей и исключает потомков уже выбранных папок.
  public static func topLevelPaths(_ paths: [String], entries: [ArchiveEntry]) throws -> [String] {
    guard !paths.isEmpty else { throw ArchiveError.invalidOperation }
    let unique = Set(paths)
    for path in unique { try ArchiveListing.validatePath(path) }
    let missing = missingFolders(among: unique.subtracting(entries.lazy.map(\.path)), in: entries)
    guard missing.isEmpty else { throw ArchiveError.invalidOperation }
    let selection = PathSubtrees(unique)
    return unique.filter { !selection.containsFolder(of: $0) }.sorted()
  }

  /// Папка может не иметь своей записи: тогда она существует только в путях вложенных файлов.
  /// Возвращает пути, которых нет и там.
  static func missingFolders(among paths: Set<String>, in entries: [ArchiveEntry]) -> Set<String> {
    var missing = paths
    guard !missing.isEmpty else { return missing }
    for entry in entries {
      for folder in entry.path.enclosingFolders { missing.remove(String(folder)) }
      if missing.isEmpty { break }
    }
    return missing
  }

  /// Возвращает запись и её потомков, включая содержимое синтетической папки.
  public static func entries(for path: String, in entries: [ArchiveEntry]) throws -> [ArchiveEntry]
  {
    try ArchiveListing.validatePath(path)
    let selection = PathSubtrees([path])
    let selected = entries.filter { selection.contains($0.path) }
    guard !selected.isEmpty else { throw ArchiveError.invalidOperation }
    return selected
  }
}
