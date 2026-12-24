import AppKit
import SwiftUI

/// Прозрачное окно острова: лежит поверх остальных на всех рабочих столах и не забирает фокус.
final class IslandPanel: NSPanel {
  convenience init(model: DropIslandModel) {
    self.init(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = .statusBar
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    let hosting = IslandHostingView(rootView: DropIslandView(model: model))
    hosting.sizingOptions = []
    hosting.onScroll = { [weak model] event in model?.scroll(event) ?? false }
    contentView = hosting
  }

  /// Место самого острова на экране; окно шире на поля для тени и анимации.
  var island: NSRect {
    get { frame.insetBy(dx: DropIslandView.margin, dy: DropIslandView.margin) }
    set {
      setFrame(
        newValue.insetBy(dx: -DropIslandView.margin, dy: -DropIslandView.margin), display: true)
    }
  }
}

/// Хост острова, который принимает жест двумя пальцами: им остров смахивают в строку меню.
final class IslandHostingView<Content: View>: NSHostingView<Content> {
  var onScroll: ((NSEvent) -> Bool)?

  override func scrollWheel(with event: NSEvent) {
    if onScroll?(event) != true { super.scrollWheel(with: event) }
  }
}

extension NSScreen {
  /// Видимая часть экрана, на котором находится точка.
  static func visibleFrame(at point: NSPoint) -> NSRect {
    (screens.first { $0.frame.contains(point) } ?? main ?? screens[0]).visibleFrame
  }
}
