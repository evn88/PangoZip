import Foundation

/// Служебные файлы и папки, которые macOS и Windows создают сами и которые не нужны получателю.
public enum SystemFiles {
  /// Точные имена; сравниваются без учёта регистра, потому что их создают разные системы.
  private static let names: Set<String> = [
    "__macosx", ".ds_store", ".appledouble", ".lsoverride", ".spotlight-v100", ".trashes",
    ".fseventsd", ".temporaryitems", ".documentrevisions-v100", ".apdisk",
    ".com.apple.timemachine.donotpresent", "icon\r", "thumbs.db", "ehthumbs.db",
    "ehthumbs_vista.db", "desktop.ini", "$recycle.bin",
  ]

  /// С этих букв начинаются имена выше: остальные файлы не нужно приводить к нижнему регистру.
  private static let firstBytes: Set<UInt8> = Set(
    names.compactMap(\.utf8.first).flatMap { byte -> [UInt8] in
      byte >= 0x61 && byte <= 0x7A ? [byte, byte - 0x20] : [byte]
    })

  /// AppleDouble «._Имя» хранит атрибуты соседнего файла и без него бесполезен.
  public static func isSystemName(_ name: String) -> Bool {
    guard let first = name.utf8.first, firstBytes.contains(first) else { return false }
    return names.contains(name.lowercased()) || (name.hasPrefix("._") && name.count > 2)
  }

  /// Путь служебный, если служебен любой его компонент: всё внутри __MACOSX тоже скрывается.
  public static func isSystemPath(_ path: String) -> Bool {
    path.utf8.split(separator: 0x2F).contains { isSystemName(String(Substring($0))) }
  }

  /// Убирает служебные узлы из дерева архива, не трогая сами записи.
  public static func filter(_ nodes: [ArchiveNode]) -> [ArchiveNode] { cleaned(nodes) ?? nodes }

  /// nil, если служебных узлов нет: тогда годится прежний массив и копировать дерево незачем.
  private static func cleaned(_ nodes: [ArchiveNode]) -> [ArchiveNode]? {
    var result: [ArchiveNode]?
    for (index, node) in nodes.enumerated() {
      let isHidden = isSystemName(node.name)
      let children = isHidden ? nil : node.children.flatMap(cleaned)
      guard isHidden || children != nil else {
        result?.append(node)
        continue
      }
      if result == nil { result = Array(nodes[..<index]) }
      if let children {
        result?.append(
          ArchiveNode(path: node.path, name: node.name, entry: node.entry, children: children))
      }
    }
    return result
  }
}
