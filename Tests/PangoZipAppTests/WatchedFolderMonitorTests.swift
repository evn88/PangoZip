import PangoZipCore
import XCTest

@testable import PangoZipApp

final class WatchedFolderMonitorTests: XCTestCase, @unchecked Sendable {
  /// Фоновый режим нужен только при наличии включённых правил.
  @MainActor
  func testBackgroundModeDependsOnEnabledRules() {
    XCTAssertFalse(WatchedFolderMonitor.isActive(rules: []))
    XCTAssertFalse(
      WatchedFolderMonitor.isActive(rules: [WatchedFolderRule(folderPath: "/a", isEnabled: false)]))
    XCTAssertTrue(
      WatchedFolderMonitor.isActive(rules: [
        WatchedFolderRule(folderPath: "/a", isEnabled: false),
        WatchedFolderRule(folderPath: "/b"),
      ]))
  }

  /// Запись журнала подставляет имя архива в локализованный текст.
  func testEventTextContainsArchiveName() {
    let event = WatchedFolderEvent(date: Date(), archiveName: "data.zip", kind: .needsPassword)
    XCTAssertTrue(event.text.contains("data.zip"))
  }

  /// Отключённый и снова подключённый диск не делает старые архивы новыми.
  @MainActor
  func testReturningFolderDoesNotTurnOldArchivesIntoNewOnes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "pangozip-watch-" + UUID().uuidString)
    let folder = root.appendingPathComponent("folder")
    let away = root.appendingPathComponent("away")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("old".utf8).write(to: folder.appendingPathComponent("old.zip"))
    var found: [String] = []
    let watch = FolderWatch(
      rule: WatchedFolderRule(folderPath: folder.path), fallbackInterval: 0.2
    ) { jobs in found += jobs.map(\.archive.lastPathComponent) }
    watch.start()
    defer { watch.stop() }
    try await Task.sleep(for: .milliseconds(500))
    try FileManager.default.moveItem(at: folder, to: away)
    try await Task.sleep(for: .milliseconds(700))
    try FileManager.default.moveItem(at: away, to: folder)
    try await Task.sleep(for: .milliseconds(500))
    try Data("new".utf8).write(to: folder.appendingPathComponent("new.zip"))
    // Новый архив ждёт две секунды неизменного размера.
    let deadline = Date().addingTimeInterval(15)
    while found.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(found, ["new.zip"])
  }
}
