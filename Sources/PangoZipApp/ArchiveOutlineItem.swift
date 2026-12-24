import PangoZipCore

/// Объект строки для NSOutlineView. Таблице нужна устойчивая ссылка на каждую строку, но у
/// закрытой папки их никто не спрашивает: дочерние объекты появляются при её раскрытии.
@MainActor
final class ArchiveOutlineItem {
  let node: ArchiveNode
  private(set) lazy var children = (node.children ?? []).map { ArchiveOutlineItem($0) }
  private lazy var childrenByPath = Dictionary(
    children.map { ($0.node.path, $0) }, uniquingKeysWith: { first, _ in first })

  init(_ node: ArchiveNode) { self.node = node }

  /// Невидимый корень над верхним уровнем таблицы.
  convenience init(roots: [ArchiveNode]) {
    self.init(ArchiveNode(path: "", name: "", entry: nil, children: roots))
  }

  var hasChildren: Bool { node.children?.isEmpty == false }

  /// Папка может не иметь своей записи в архиве или не иметь содержимого.
  var isFolder: Bool { node.entry?.isDirectory != false || hasChildren }

  /// Находит строку по пути, спускаясь по папкам. В результатах поиска нет вложенности: там все
  /// пути лежат на верхнем уровне.
  func descendant(at path: String) -> ArchiveOutlineItem? {
    if let item = childrenByPath[path] { return item }
    var folder = self
    var position = path.utf8.startIndex
    while let slash = path.utf8[position...].firstIndex(of: 0x2F) {
      guard let next = folder.childrenByPath[String(path[..<slash])] else { return nil }
      folder = next
      position = path.utf8.index(after: slash)
    }
    return folder === self ? nil : folder.childrenByPath[path]
  }
}
