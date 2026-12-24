import AppKit
import PangoZipCore
import UniformTypeIdentifiers

/// Тексты и значки ячеек таблицы. При прокрутке они нужны для каждой появившейся строки, поэтому
/// форматтеры, значки и названия типов создаются один раз.
@MainActor
final class ArchiveCellFormatter {
  /// Значения этих колонок у папок появляются после подсчёта содержимого.
  static let calculatedColumns: Set<ArchiveColumn> = [
    .size, .compression, .fileCount, .folderCount,
  ]
  private static let missing = "—"
  private static let representedKeys = Set(ArchiveColumn.allCases.compactMap(\.metadataKey))

  private let bytes: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter
  }()
  private let date: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .short
    return formatter
  }()
  private let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0...1))
  private let folderKind = L10n.tr("Папка")
  private let fileKind = L10n.tr("Файл")
  private let yes = L10n.tr("Да")
  private let no = L10n.tr("Нет")
  private var kinds: [String: String] = [:]

  private(set) lazy var folderImage = NSImage(
    systemSymbolName: "folder.fill", accessibilityDescription: folderKind)
  private(set) lazy var fileImage = NSImage(
    systemSymbolName: "doc", accessibilityDescription: fileKind)

  /// `details` — подсчитанное содержимое папки или сведения о файле; nil, пока их нет.
  func text(
    for column: ArchiveColumn, node: ArchiveNode, isFolder: Bool, details: ArchiveItemDetails?,
    isCalculating: Bool
  ) -> String {
    let entry = node.entry
    let pending = isFolder && isCalculating ? "…" : Self.missing
    let value: String? =
      switch column {
      case .name: node.name
      case .size: details.map { $0.size.map(size) ?? pending } ?? pending
      case .compression:
        details?.compressionSavings.map {
          approximate(details) + ($0 / 100).formatted(percent)
        } ?? pending
      case .packed:
        isFolder ? nil : details?.packedSize.map { approximate(details) + size($0) }
      case .kind: isFolder ? folderKind : kind(of: node.name)
      case .modified: entry?.modifiedAt.map(date.string(from:))
      case .created: entry?.createdAt.map(date.string(from:))
      case .method: isFolder ? nil : entry?.method
      case .permissions: entry?.permissions
      case .owner: entry?.owner
      case .group: entry?.group
      case .encrypted: entry.map { $0.isEncrypted ? yes : no }
      case .checksum: entry?.checksum
      case .path: node.path
      case .specialFile: entry.map { $0.isSymbolicLink ? yes : no }
      case .fileCount: isFolder ? details?.fileCount.formatted() ?? pending : nil
      case .folderCount: isFolder ? details?.folderCount.formatted() ?? pending : nil
      case .otherMetadata: entry.map(otherMetadata)
      default: column.metadataKey.flatMap { entry?.additionalMetadata[$0] }
      }
    guard let value, !value.isEmpty else { return Self.missing }
    return value
  }

  /// Для сплошного 7z доля файла в общем блоке оценочная, поэтому со знаком «≈».
  private func approximate(_ details: ArchiveItemDetails?) -> String {
    details?.isPackedSizeEstimated == true ? "≈ " : ""
  }

  private func size(_ value: UInt64) -> String {
    bytes.string(fromByteCount: Int64(clamping: value))
  }

  /// Описание типа приходит из системной базы: у архива с тысячами файлов типов всего несколько.
  private func kind(of name: String) -> String {
    let ext = (name as NSString).pathExtension
    if let known = kinds[ext] { return known }
    let kind =
      UTType(filenameExtension: ext)?.localizedDescription
      ?? (ext.isEmpty ? fileKind : ext.uppercased())
    kinds[ext] = kind
    return kind
  }

  private func otherMetadata(_ entry: ArchiveEntry) -> String {
    entry.additionalMetadata.filter { !Self.representedKeys.contains($0.key) }
      .sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
  }
}
