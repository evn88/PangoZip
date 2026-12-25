import Foundation
import PangoZipCore
import XCTest

@testable import PangoZipApp

final class WorkingCopyMonitorTests: XCTestCase {
  /// Копия предлагается к сохранению, только когда редактор закончил запись, и один раз на версию.
  func testChangeIsReportedAfterItSettles() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("one".utf8).write(to: file)
    let edit = ArchiveEdit(
      sessionID: UUID(), entry: ArchiveEntry(path: "note.txt", isDirectory: false), fileURL: file)
    var monitor = WorkingCopyMonitor()
    try monitor.watch(edit)
    XCTAssertTrue(monitor.settledChanges(in: [edit]).isEmpty)
    XCTAssertFalse(monitor.hasUnsavedChanges(in: [edit]))

    try Data("longer".utf8).write(to: file)
    XCTAssertTrue(monitor.settledChanges(in: [edit]).isEmpty, "Запись могла ещё не закончиться")
    XCTAssertTrue(monitor.hasUnsavedChanges(in: [edit]))
    XCTAssertEqual(monitor.settledChanges(in: [edit]).map(\.id), [edit.id])

    monitor.markFailed(try WorkingCopyMonitor.snapshots(of: [edit]))
    XCTAssertTrue(monitor.settledChanges(in: [edit]).isEmpty, "Та же версия уже не сохранилась")
    XCTAssertTrue(monitor.hasUnsavedChanges(in: [edit]))

    monitor.markSaved(try WorkingCopyMonitor.snapshots(of: [edit]))
    XCTAssertTrue(monitor.settledChanges(in: [edit]).isEmpty)
    XCTAssertFalse(monitor.hasUnsavedChanges(in: [edit]))
  }
}
