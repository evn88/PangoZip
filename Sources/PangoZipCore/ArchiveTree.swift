import Foundation

extension ArchiveListing {
  /// Собирает дерево из плоского списка: добавляет папки, которых в нём нет, и отклоняет
  /// совмещение файла с папкой. Уникальность самих путей проверяет разбор списка.
  public static func tree(from entries: [ArchiveEntry]) throws -> [ArchiveNode] {
    var builder = TreeBuilder()
    for entry in entries { try builder.add(entry) }
    return try builder.finish()
  }

  private struct TreeBuilder {
    private struct Folder {
      var entry: ArchiveEntry
      let name: String
      var files: [ArchiveNode] = []
      var folders: [Int] = []
    }

    /// Папка с номером 0 — корень архива.
    private var folders = [Folder(entry: ArchiveEntry(path: "", isDirectory: true), name: "")]
    private var numbers: [String: Int] = ["": 0]
    /// Соседние записи списка чаще всего лежат в одной папке.
    private var last = (path: "", number: 0)

    mutating func add(_ entry: ArchiveEntry) throws {
      let (parent, name) = Self.split(entry.path)
      if entry.isDirectory {
        folders[number(of: entry.path)].entry = entry
      } else {
        folders[number(of: parent)].files.append(
          ArchiveNode(path: entry.path, name: name, entry: entry, children: nil))
      }
    }

    /// Находит папку, создавая по пути недостающие.
    private mutating func number(of path: String) -> Int {
      if last.path == path { return last.number }
      if let known = numbers[path] {
        last = (path, known)
        return known
      }
      let (parent, name) = Self.split(path)
      let owner = number(of: parent)
      let created = folders.count
      folders.append(Folder(entry: ArchiveEntry(path: path, isDirectory: true), name: name))
      folders[owner].folders.append(created)
      numbers[path] = created
      last = (path, created)
      return created
    }

    private static func split(_ path: String) -> (parent: String, name: String) {
      guard let slash = path.utf8.lastIndex(of: 0x2F) else { return ("", path) }
      return (String(path[..<slash]), String(path[path.utf8.index(after: slash)...]))
    }

    /// Вложенная папка всегда создана позже своей родительской, поэтому обход с конца к началу
    /// встречает папку уже с готовыми потомками.
    func finish() throws -> [ArchiveNode] {
      for folder in folders {
        for file in folder.files where numbers[file.path] != nil {
          throw ArchiveError.duplicatePath
        }
      }
      let sorted = sortedContents()
      var children = [[ArchiveNode]](repeating: [], count: folders.count)
      for number in folders.indices.reversed() {
        children[number] =
          sorted[number].folders.map { index in
            let folder = folders[index]
            return ArchiveNode(
              path: folder.entry.path, name: folder.name, entry: folder.entry,
              children: children[index])
          } + sorted[number].files
      }
      return children[0]
    }

    /// Папки идут перед файлами, внутри групп порядок как в Finder. Сравнение имён по правилам
    /// языка — самая долгая часть построения дерева, поэтому папки сортируются параллельно.
    private func sortedContents() -> [(folders: [Int], files: [ArchiveNode])] {
      func sort(_ folder: Folder) -> (folders: [Int], files: [ArchiveNode]) {
        (
          folder.folders.sorted { Self.precedes(folders[$0].name, folders[$1].name) },
          folder.files.sorted { Self.precedes($0.name, $1.name) }
        )
      }
      return ParallelMap.map(folders, minimumBatch: 32, sort)
    }

    private static func precedes(_ left: String, _ right: String) -> Bool {
      left.localizedStandardCompare(right) == .orderedAscending
    }
  }
}
