import AppKit
import PangoZipCore
import XCTest

@testable import PangoZipApp

/// Ручной замер времени, на которое таблица занимает главный поток: запуск как у `PerformanceTests`.
/// Кадр при 60 Гц длится 0,0167 секунды.
@MainActor
final class TablePerformanceTests: XCTestCase {
  func testTableOfHundredThousandEntries() async throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["PANGOZIP_BENCHMARK"] == "1",
      "PANGOZIP_BENCHMARK не задан")
    _ = NSApplication.shared
    let entries = (0..<100_000).map {
      ArchiveEntry(
        path: "Папка \($0 / 200)/Отчёт \($0).txt", size: 1000 + UInt64($0),
        modifiedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double($0)), packedSize: 250)
    }
    let session = ArchiveSession(
      url: URL(fileURLWithPath: "/tmp/performance.zip"), entries: entries,
      roots: try ArchiveListing.tree(from: entries))
    let model = ArchiveBrowserModel()
    await model.apply(session)
    while model.areFolderDetailsLoading { try await Task.sleep(for: .milliseconds(5)) }
    let view = ArchiveOutlineView(model: model)
    let coordinator = view.makeCoordinator()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    let outline = NSOutlineView(frame: scroll.bounds)
    coordinator.configureColumns(in: outline)
    outline.outlineTableColumn = outline.tableColumns.first
    outline.dataSource = coordinator
    outline.delegate = coordinator
    scroll.documentView = outline
    window.contentView = scroll
    coordinator.outline = outline

    report("table show 100k") { coordinator.update(view) }
    report("table 100 progress updates") { for _ in 0..<100 { coordinator.update(view) } }
    outline.expandItem(outline.item(atRow: 0))
    let columns = outline.tableColumns.prefix(5)
    report("table cells of 1000 rows") {
      for index in 0..<1000 {
        guard let item = outline.item(atRow: index % outline.numberOfRows) else { continue }
        for column in columns {
          _ = coordinator.outlineView(outline, viewFor: column, item: item)
        }
      }
    }
    report("table select 100 rows") {
      for row in 1...100 {
        outline.selectRowIndexes([row], byExtendingSelection: false)
        coordinator.update(view)
        _ = (model.canOpenSelection, model.canQuickLook, model.selectedItemDetails)
      }
    }
    report("table search 5 letters") {
      for query in ["о", "от", "отч", "отчё", "отчёт"] {
        model.searchText = query
        coordinator.update(view)
      }
    }
    while model.visibleContents.filter.query != "отчёт" {
      try await Task.sleep(for: .milliseconds(5))
    }
    report("table show 100k found") { coordinator.update(view) }
    _ = await model.requestTermination()
  }

  private func report(_ name: String, _ body: () -> Void) {
    let duration = ContinuousClock().measure(body)
    let seconds =
      Double(duration.components.attoseconds) / 1e18 + Double(duration.components.seconds)
    print("BENCH: \(name) \(String(format: "%.4f", seconds))")
  }
}
