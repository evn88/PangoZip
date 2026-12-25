import XCTest

@testable import PangoZipCore

final class ArchiveListFilterTests: XCTestCase {
  /// Без запроса список показывает дерево, а служебные файлы убирает только по настройке.
  func testEmptyQueryKeepsTree() throws {
    let session = try session(["docs/a.txt", "docs/.DS_Store", "__MACOSX/docs/._a.txt", "b.txt"])
    let full = try ArchiveListFilter(query: "  ", hidesSystemFiles: false).nodes(of: session)
    XCTAssertEqual(full, session.roots)
    let clean = try ArchiveListFilter(query: "", hidesSystemFiles: true).nodes(of: session)
    XCTAssertEqual(clean.map(\.path), ["docs", "b.txt"])
    XCTAssertEqual(clean.first?.children?.map(\.path), ["docs/a.txt"])
  }

  /// Поиск не различает регистр, смотрит на весь путь и сохраняет порядок записей.
  func testQueryFindsPathsInArchiveOrder() throws {
    let session = try session(["Отчёты/план.txt", "docs/ПЛАН.md", "z/.DS_Store", "план"])
    let found = try ArchiveListFilter(query: " план\n", hidesSystemFiles: true).nodes(of: session)
    XCTAssertEqual(found.map(\.path), ["Отчёты/план.txt", "docs/ПЛАН.md", "план"])
    XCTAssertEqual(found.map(\.name), found.map(\.path))
    XCTAssertTrue(found.allSatisfy { $0.children == nil && $0.entry != nil })
    let system = ArchiveListFilter(query: "ds_store", hidesSystemFiles: true)
    XCTAssertEqual(try system.nodes(of: session), [])
    let shown = ArchiveListFilter(query: "ds_store", hidesSystemFiles: false)
    XCTAssertEqual(try shown.nodes(of: session).map(\.path), ["z/.DS_Store"])
  }

  /// Большой список обрабатывается порциями: ни одна запись не теряется на их границах.
  func testLargeListIsSearchedCompletelyAndCanBeCancelled() async throws {
    let session = try session((0..<40_000).map { "folder\($0 / 100)/file\($0).txt" })
    let filter = ArchiveListFilter(query: "FILE", hidesSystemFiles: true)
    XCTAssertEqual(try filter.nodes(of: session).map(\.path), session.entries.map(\.path))
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try filter.nodes(of: session).count
    }
    do {
      _ = try await cancelled.value
      XCTFail("Отменённый поиск не должен возвращать результат")
    } catch is CancellationError {}
  }

  /// Снимок архива находит записи и папки без собственной записи по точному пути.
  func testSessionFindsEntriesAndImplicitFolders() throws {
    let session = try session(["a/b/c.txt", "d.txt"])
    XCTAssertEqual(session.entry(at: "a/b/c.txt")?.path, "a/b/c.txt")
    XCTAssertNil(session.entry(at: "a/b"))
    XCTAssertEqual(
      session.existing(["a", "a/b", "a/b/c.txt", "d.txt", "a/b/c", "b", "d.txt/x"]),
      ["a", "a/b", "a/b/c.txt", "d.txt"])
    XCTAssertEqual(session.existing([]), [])
  }

  private func session(_ paths: [String]) throws -> ArchiveSession {
    let entries = paths.map { ArchiveEntry(path: $0, size: 1) }
    return ArchiveSession(
      url: URL(fileURLWithPath: "/tmp/filter.zip"), entries: entries,
      roots: try ArchiveListing.tree(from: entries))
  }
}
