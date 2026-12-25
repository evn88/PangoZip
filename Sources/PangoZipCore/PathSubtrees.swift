/// Набор путей вместе со всем их содержимым: выбранные файлы и папки.
///
/// Принадлежность проверяется по самому пути и его папкам, поэтому время зависит от глубины пути,
/// а не от размера выборки. Перебор выборки для каждой записи на архиве в сто тысяч файлов
/// занимал бы минуты.
struct PathSubtrees: Sendable {
  private let roots: Set<Substring>

  init(_ paths: some Sequence<String>) { roots = Set(paths.map { $0[...] }) }

  func contains(_ path: String) -> Bool { roots.contains(path[...]) || containsFolder(of: path) }

  /// Проверяет только папки, в которых лежит путь, без него самого.
  func containsFolder(of path: String) -> Bool {
    path.enclosingFolders.contains { roots.contains($0) }
  }
}

extension String {
  /// Папки, в которых лежит путь, от внешней к внутренней: «a/b/c» → «a», «a/b».
  var enclosingFolders: some Sequence<Substring> {
    sequence(state: startIndex) { position -> Substring? in
      guard let slash = self.utf8[position...].firstIndex(of: 0x2F) else { return nil }
      position = self.utf8.index(after: slash)
      return self[..<slash]
    }
  }
}
