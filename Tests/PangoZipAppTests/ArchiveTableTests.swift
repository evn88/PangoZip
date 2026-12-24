import AppKit
import Combine
import PangoZipCore
import XCTest

@testable import PangoZipApp

@MainActor
final class ArchiveTableTests: XCTestCase {
  /// Ход операции меняется несколько раз в секунду и не должен перерисовывать всё окно.
  func testProgressDoesNotRedrawWindow() {
    let model = ArchiveBrowserModel()
    var windowChanges = 0
    var progressChanges = 0
    let subscriptions = [
      model.objectWillChange.sink { windowChanges += 1 },
      model.progress.objectWillChange.sink { progressChanges += 1 },
    ]
    model.progress.current = ArchiveProgress(phase: .extracting, fraction: 0.5)
    XCTAssertEqual(windowChanges, 0)
    XCTAssertEqual(progressChanges, 1)
    XCTAssertEqual(model.progress.fraction, 0.5)
    model.progress.current = ArchiveProgress(phase: .preparing, fraction: 0.5)
    XCTAssertNil(model.progress.fraction, "До начала работы доля неизвестна")
    for subscription in subscriptions { subscription.cancel() }
  }

  /// В большом архиве поиск идёт в фоне: до его конца таблица показывает прежние строки,
  /// а результат устаревшего запроса не заменяет более новый.
  func testLargeSearchKeepsRowsUntilResultIsReady() async throws {
    let model = ArchiveBrowserModel()
    await model.apply(try session((0..<20_000).map { "folder/file\($0).txt" }))
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["folder"])
    model.searchText = "file1"
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["folder"])
    model.searchText = "file19999"
    try await waitUntil { model.visibleContents.filter.query == "file19999" }
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["folder/file19999.txt"])
    let revision = model.visibleContents.revision
    model.searchText = "file19999 "
    XCTAssertEqual(model.visibleContents.revision, revision, "Пробел в конце не меняет запрос")
    model.searchText = "file2"
    model.searchText = "file19999"
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["folder/file19999.txt"])
    model.searchText = ""
    try await waitUntil { model.visibleContents.filter.query.isEmpty }
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["folder"])
    _ = await model.requestTermination()
    XCTAssertTrue(model.visibleContents.roots.isEmpty)
  }

  /// Настройка скрывает служебные файлы в открытом архиве сразу.
  func testHidingSystemFilesUpdatesOpenArchive() async throws {
    let model = ArchiveBrowserModel()
    model.hidesSystemFiles = true
    await model.apply(try session(["a.txt", ".DS_Store"]))
    XCTAssertEqual(model.visibleContents.roots.map(\.path), ["a.txt"])
    model.hidesSystemFiles = false
    XCTAssertEqual(Set(model.visibleContents.roots.map(\.path)), ["a.txt", ".DS_Store"])
    _ = await model.requestTermination()
  }

  /// После изменения архива остаются на месте прокрутка, раскрытые папки и выделение.
  func testRefreshKeepsScrollPositionExpansionAndSelection() async throws {
    _ = NSApplication.shared
    let model = ArchiveBrowserModel()
    let id = UUID()
    let paths = (0..<300).map { "docs/file\($0).txt" }
    await model.apply(try session(paths, id: id))
    let view = ArchiveOutlineView(model: model)
    let coordinator = view.makeCoordinator()
    let (window, outline) = table(for: coordinator)
    defer { window.orderOut(nil) }
    coordinator.update(view)
    XCTAssertEqual(outline.numberOfRows, 1)
    outline.expandItem(outline.item(atRow: 0))
    XCTAssertEqual(outline.numberOfRows, 301)
    outline.selectRowIndexes([150], byExtendingSelection: false)
    let selected = model.selectedPaths
    XCTAssertEqual(selected.count, 1)
    outline.scrollRowToVisible(160)
    let clip = try XCTUnwrap(outline.enclosingScrollView?.contentView)
    let position = clip.bounds.origin.y
    XCTAssertGreaterThan(position, 100)

    await model.apply(try session(paths + ["zebra.txt"], id: id))
    coordinator.update(view)
    XCTAssertEqual(outline.numberOfRows, 302)
    XCTAssertEqual(clip.bounds.origin.y, position, accuracy: 1)
    XCTAssertEqual(model.selectedPaths, selected)
    XCTAssertEqual(outline.selectedRowIndexes, [150])

    // Путь, выделенный в закрытой папке, выделяется в таблице после её раскрытия.
    outline.collapseItem(outline.item(atRow: 0))
    model.selectedPaths = ["docs/file7.txt"]
    coordinator.update(view)
    XCTAssertTrue(outline.selectedRowIndexes.isEmpty)
    outline.expandItem(outline.item(atRow: 0))
    coordinator.update(view)
    XCTAssertEqual(outline.selectedRowIndexes.count, 1)
    _ = await model.requestTermination()
  }

  /// Строки закрытых папок не создаются, но по пути находятся и в дереве, и в плоском списке.
  func testOutlineItemsAreFoundByPath() throws {
    let tree = ArchiveOutlineItem(roots: try session(["a/b/c.txt", "a/d.txt", "e.txt"]).roots)
    XCTAssertEqual(tree.children.map(\.node.path), ["a", "e.txt"])
    let file = try XCTUnwrap(tree.descendant(at: "a/b/c.txt"))
    XCTAssertFalse(file.isFolder)
    XCTAssertTrue(try XCTUnwrap(tree.descendant(at: "a/b")).children.first === file)
    for path in ["", "a/x", "a/b/c.txt/d", "x/y", "e.txt/"] {
      XCTAssertNil(tree.descendant(at: path), path)
    }
    let entry = ArchiveEntry(path: "a/b/c.txt", size: 1)
    let list = ArchiveOutlineItem(
      roots: [ArchiveNode(path: entry.path, name: entry.path, entry: entry, children: nil)])
    XCTAssertEqual(list.descendant(at: "a/b/c.txt")?.node.entry, entry)
  }

  private func table(for coordinator: ArchiveOutlineView.Coordinator) -> (NSWindow, NSOutlineView) {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    let outline = NSOutlineView(frame: scroll.bounds)
    coordinator.configureColumns(in: outline)
    outline.outlineTableColumn = outline.tableColumns.first
    outline.dataSource = coordinator
    outline.delegate = coordinator
    scroll.documentView = outline
    window.contentView = scroll
    coordinator.outline = outline
    window.layoutIfNeeded()
    return (window, outline)
  }

  private func session(_ paths: [String], id: UUID = UUID()) throws -> ArchiveSession {
    let entries = paths.map { ArchiveEntry(path: $0, size: 1000, packedSize: 250) }
    return ArchiveSession(
      id: id, url: URL(fileURLWithPath: "/tmp/table.zip"), entries: entries,
      roots: try ArchiveListing.tree(from: entries))
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(condition())
  }
}
