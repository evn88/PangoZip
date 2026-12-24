import AppKit
import XCTest

@testable import PangoZipApp

final class DropIslandPlacementTests: XCTestCase {
  /// Второй экран слева от основного: координаты начинаются не с нуля.
  private let visible = NSRect(x: -1440, y: 100, width: 1440, height: 860)
  private let size = CGSize(width: 138, height: 32)
  private let room = CGSize(width: 340, height: 168)

  func testTopAndEdgeIgnoreCursor() {
    let point = NSPoint(x: -100, y: 200)
    XCTAssertEqual(
      DropIslandPlacement.top.frame(for: size, near: point, room: room, in: visible),
      NSRect(x: -789, y: 922, width: 138, height: 32))
    XCTAssertEqual(
      DropIslandPlacement.edge.frame(for: size, near: point, room: room, in: visible),
      NSRect(x: -146, y: 514, width: 138, height: 32))
  }

  func testCursorPlacementIsCenteredAtPoint() {
    let frame = DropIslandPlacement.cursor.frame(
      for: size, near: NSPoint(x: -700, y: 500), room: room, in: visible)
    XCTAssertEqual(frame, NSRect(x: -769, y: 484, width: 138, height: 32))
  }

  /// Ярлычок стоит там, где поместится раскрытая площадка, иначе при раскрытии остров съехал бы.
  func testCursorPlacementKeepsRoomInsideScreen() {
    for point in [NSPoint(x: -5000, y: -5000), NSPoint(x: 5000, y: 5000)] {
      let label = DropIslandPlacement.cursor.frame(for: size, near: point, room: room, in: visible)
      let open = DropIslandPlacement.cursor.frame(for: room, near: point, room: room, in: visible)
      XCTAssertTrue(visible.contains(open))
      XCTAssertEqual(label.midX, open.midX)
      XCTAssertEqual(label.midY, open.midY)
    }
  }
}
