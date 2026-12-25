import Foundation

/// Что показывает список архива: дерево целиком или найденное по имени и пути одним списком.
public struct ArchiveListFilter: Equatable, Sendable {
  public let query: String
  /// Служебные файлы систем (__MACOSX, .DS_Store и т. п.) скрываются только в списке, не в архиве.
  public let hidesSystemFiles: Bool

  public init(query: String, hidesSystemFiles: Bool) {
    self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    self.hidesSystemFiles = hidesSystemFiles
  }

  /// Отбирает узлы на всех ядрах. Отмена задачи проверяется между порциями записей.
  public func nodes(of session: ArchiveSession) throws -> [ArchiveNode] {
    guard !query.isEmpty else {
      return hidesSystemFiles ? SystemFiles.filter(session.roots) : session.roots
    }
    let portion = 16_384
    var found: [ArchiveNode] = []
    for start in stride(from: 0, to: session.entries.count, by: portion) {
      if start > 0 { try Task.checkCancellation() }
      let entries = Array(session.entries[start..<min(start + portion, session.entries.count)])
      let matches = ParallelMap.map(entries, minimumBatch: 512, isVisible)
      for (entry, isMatch) in zip(entries, matches) where isMatch {
        found.append(ArchiveNode(path: entry.path, name: entry.path, entry: entry, children: nil))
      }
    }
    return found
  }

  private func isVisible(_ entry: ArchiveEntry) -> Bool {
    entry.path.localizedCaseInsensitiveContains(query)
      && !(hidesSystemFiles && SystemFiles.isSystemPath(entry.path))
  }
}
