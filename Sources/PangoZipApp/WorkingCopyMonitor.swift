import Foundation
import PangoZipCore

/// Помнит, какими были рабочие копии при последнем сохранении, проверке и ошибке, и находит те,
/// которые внешний редактор уже дописал.
struct WorkingCopyMonitor {
  private var saved: [UUID: WorkingCopySnapshot] = [:]
  private var observed: [UUID: WorkingCopySnapshot] = [:]
  private var failed: [UUID: WorkingCopySnapshot] = [:]

  static func snapshots(of edits: [ArchiveEdit]) throws -> [UUID: WorkingCopySnapshot] {
    try Dictionary(
      uniqueKeysWithValues: edits.map { ($0.id, try WorkingCopySnapshot($0.fileURL)) })
  }

  /// Нынешнее содержимое новой копии совпадает с архивом.
  mutating func watch(_ edit: ArchiveEdit) throws {
    let snapshot = try WorkingCopySnapshot(edit.fileURL)
    saved[edit.id] = snapshot
    observed[edit.id] = snapshot
  }

  /// Копии с новым содержимым, которое не изменилось с прошлой проверки: редактор закончил запись.
  /// Содержимое, которое уже не удалось сохранить, второй раз не предлагается.
  mutating func settledChanges(in edits: [ArchiveEdit]) -> [ArchiveEdit] {
    var changes: [ArchiveEdit] = []
    for edit in edits {
      guard let snapshot = try? WorkingCopySnapshot(edit.fileURL) else { continue }
      if snapshot != saved[edit.id], snapshot == observed[edit.id], snapshot != failed[edit.id] {
        changes.append(edit)
      }
      observed[edit.id] = snapshot
    }
    return changes
  }

  func hasUnsavedChanges(in edits: [ArchiveEdit]) -> Bool {
    edits.contains { (try? WorkingCopySnapshot($0.fileURL)) != saved[$0.id] }
  }

  mutating func markSaved(_ snapshots: [UUID: WorkingCopySnapshot]) {
    for (id, snapshot) in snapshots {
      saved[id] = snapshot
      failed[id] = nil
    }
  }

  mutating func markFailed(_ snapshots: [UUID: WorkingCopySnapshot]) {
    for (id, snapshot) in snapshots { failed[id] = snapshot }
  }
}
