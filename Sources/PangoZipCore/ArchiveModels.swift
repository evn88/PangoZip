import Foundation

/// Запись архива. Поля лежат в общем неизменяемом объекте: списки, словари и деревья на сотни тысяч
/// файлов копируют и сравнивают ссылку, а не двадцать полей.
public struct ArchiveEntry: Identifiable, Hashable, Sendable {
  private final class Fields: Sendable {
    let path: String
    let size: UInt64
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let createdAt: Date?
    let modifiedAt: Date?
    let permissions: String?
    let owner: String?
    let group: String?
    let isEncrypted: Bool
    let checksum: String?
    let method: String?
    let packedSize: UInt64?
    let estimatedPackedSize: UInt64?
    let additionalMetadata: [String: String]

    init(
      path: String, size: UInt64, isDirectory: Bool, isSymbolicLink: Bool, createdAt: Date?,
      modifiedAt: Date?, permissions: String?, owner: String?, group: String?, isEncrypted: Bool,
      checksum: String?, method: String?, packedSize: UInt64?, estimatedPackedSize: UInt64?,
      additionalMetadata: [String: String]
    ) {
      self.path = path
      self.size = size
      self.isDirectory = isDirectory
      self.isSymbolicLink = isSymbolicLink
      self.createdAt = createdAt
      self.modifiedAt = modifiedAt
      self.permissions = permissions
      self.owner = owner
      self.group = group
      self.isEncrypted = isEncrypted
      self.checksum = checksum
      self.method = method
      self.packedSize = packedSize
      self.estimatedPackedSize = estimatedPackedSize
      self.additionalMetadata = additionalMetadata
    }
  }

  private let fields: Fields

  public var id: String { fields.path }
  public var path: String { fields.path }
  public var size: UInt64 { fields.size }
  public var isDirectory: Bool { fields.isDirectory }
  public var isSymbolicLink: Bool { fields.isSymbolicLink }
  public var createdAt: Date? { fields.createdAt }
  public var modifiedAt: Date? { fields.modifiedAt }
  public var permissions: String? { fields.permissions }
  public var owner: String? { fields.owner }
  public var group: String? { fields.group }
  public var isEncrypted: Bool { fields.isEncrypted }
  public var checksum: String? { fields.checksum }
  public var method: String? { fields.method }
  public var packedSize: UInt64? { fields.packedSize }
  /// Оценка для файла из общего solid-блока 7z: его доля упакованного блока по исходному размеру.
  /// Точного размера у такого файла нет, поэтому оценка хранится отдельно от `packedSize`.
  public var estimatedPackedSize: UInt64? { fields.estimatedPackedSize }
  public var additionalMetadata: [String: String] { fields.additionalMetadata }

  /// Сохраняет метаданные записи; безопасность пути проверяет парсер перед использованием.
  public init(
    path: String, size: UInt64 = 0, isDirectory: Bool = false, isSymbolicLink: Bool = false,
    createdAt: Date? = nil, modifiedAt: Date? = nil, permissions: String? = nil,
    owner: String? = nil, group: String? = nil, isEncrypted: Bool = false, checksum: String? = nil,
    method: String? = nil, packedSize: UInt64? = nil, estimatedPackedSize: UInt64? = nil,
    additionalMetadata: [String: String] = [:]
  ) {
    fields = Fields(
      path: path, size: size, isDirectory: isDirectory, isSymbolicLink: isSymbolicLink,
      createdAt: createdAt, modifiedAt: modifiedAt, permissions: permissions, owner: owner,
      group: group, isEncrypted: isEncrypted, checksum: checksum, method: method,
      packedSize: packedSize, estimatedPackedSize: estimatedPackedSize,
      additionalMetadata: additionalMetadata)
  }

  /// Та же запись, у которой размер блока заменён долей файла: точного размера у файла нет.
  func inSharedBlock(estimatedPackedSize: UInt64?) -> Self {
    Self(
      path: path, size: size, isDirectory: isDirectory, isSymbolicLink: isSymbolicLink,
      createdAt: createdAt, modifiedAt: modifiedAt, permissions: permissions, owner: owner,
      group: group, isEncrypted: isEncrypted, checksum: checksum, method: method,
      estimatedPackedSize: estimatedPackedSize, additionalMetadata: additionalMetadata)
  }

  public static func == (left: Self, right: Self) -> Bool {
    let a = left.fields
    let b = right.fields
    if a === b { return true }
    return a.path == b.path && a.size == b.size && a.isDirectory == b.isDirectory
      && a.isSymbolicLink == b.isSymbolicLink && a.createdAt == b.createdAt
      && a.modifiedAt == b.modifiedAt && a.permissions == b.permissions && a.owner == b.owner
      && a.group == b.group && a.isEncrypted == b.isEncrypted && a.checksum == b.checksum
      && a.method == b.method && a.packedSize == b.packedSize
      && a.estimatedPackedSize == b.estimatedPackedSize
      && a.additionalMetadata == b.additionalMetadata
  }

  public func hash(into hasher: inout Hasher) { hasher.combine(fields.path) }
}

public struct ArchiveNode: Identifiable, Hashable, Sendable {
  public var id: String { path }
  public let path: String
  public let name: String
  public let entry: ArchiveEntry?
  public let children: [ArchiveNode]?

  /// Допускает синтетическую папку без исходной записи; nil children обозначает файл.
  public init(path: String, name: String, entry: ArchiveEntry?, children: [ArchiveNode]?) {
    self.path = path
    self.name = name
    self.entry = entry
    self.children = children
  }
}

public struct ArchiveSession: Sendable {
  public let id: UUID
  public let url: URL
  public let entries: [ArchiveEntry]
  public let roots: [ArchiveNode]
  public let format: String
  public let canModify: Bool
  /// Кодировка, из которой перекодированы имена; nil — имена прочитаны как есть.
  public let nameEncoding: ArchiveNameEncoding?

  private let index: [String: ArchiveEntry]

  /// Создаёт снимок сеанса; право выполнять операции подтверждает состояние ArchiveService.
  public init(
    id: UUID = UUID(), url: URL, entries: [ArchiveEntry], roots: [ArchiveNode],
    format: String = "unknown", canModify: Bool = false, nameEncoding: ArchiveNameEncoding? = nil
  ) {
    let index = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    self.init(
      id: id, url: url, contents: ArchiveContents(entries: entries, index: index, roots: roots),
      format: format, canModify: canModify, nameEncoding: nameEncoding)
  }

  /// Делит с сервисом уже построенные список, дерево и указатель по пути.
  init(
    id: UUID, url: URL, contents: ArchiveContents, format: String, canModify: Bool,
    nameEncoding: ArchiveNameEncoding?
  ) {
    self.id = id
    self.url = url
    entries = contents.entries
    roots = contents.roots
    index = contents.index
    self.format = format
    self.canModify = canModify
    self.nameEncoding = nameEncoding
  }

  /// Находит запись по точному пути без перебора списка.
  public func entry(at path: String) -> ArchiveEntry? { index[path] }

  /// Оставляет пути, которые есть в архиве, включая папки без собственной записи.
  public func existing(_ paths: Set<String>) -> Set<String> {
    let unlisted = paths.filter { index[$0] == nil }
    return paths.subtracting(ArchiveSelection.missingFolders(among: unlisted, in: entries))
  }
}

public struct ArchiveEdit: Identifiable, Hashable, Sendable {
  public let id: UUID
  public let sessionID: UUID
  public let entry: ArchiveEntry
  public let fileURL: URL

  /// Связывает рабочую копию с записью и сеансом; сервис проверяет её перед сохранением.
  public init(id: UUID = UUID(), sessionID: UUID, entry: ArchiveEntry, fileURL: URL) {
    self.id = id
    self.sessionID = sessionID
    self.entry = entry
    self.fileURL = fileURL
  }
}
