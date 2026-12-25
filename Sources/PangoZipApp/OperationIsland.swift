import AppKit

/// Остров для операций из контекстного меню Finder: та же строка с ходом, что и после броска.
@MainActor
final class OperationIsland {
  let model = DropIslandModel()
  private var panel: IslandPanel?
  private var frame: NSRect?
  private var hideTask: Task<Void, Never>?

  var isVisible: Bool { model.phase != .hidden }

  /// Показывает или обновляет строку операции; место выбирается один раз при первом показе.
  func show(_ phase: DropIslandModel.Phase, title: String, subtitle: String, fraction: Double?) {
    hideTask?.cancel()
    // Присваивание того же значения тоже перерисовало бы остров.
    model.update(\.title, to: title)
    model.update(\.subtitle, to: subtitle)
    model.update(\.fraction, to: fraction)
    guard model.phase != phase else { return }
    let panel = self.panel ?? IslandPanel(model: model)
    self.panel = panel
    let frame = self.frame ?? placeIsland()
    self.frame = frame
    panel.island = frame
    panel.orderFrontRegardless()
    model.phase = phase
  }

  /// Убирает остров; окно закрывается после анимации исчезновения.
  func hide() {
    guard isVisible else { return }
    model.phase = .hidden
    hideTask?.cancel()
    hideTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(600))
      guard !Task.isCancelled else { return }
      self?.panel?.orderOut(nil)
    }
  }

  /// Строка встаёт над курсором, где только что было меню, или на место из настроек.
  private func placeIsland() -> NSRect {
    model.placement = DropIslandSettings.placement
    let mouse = NSEvent.mouseLocation
    let size = DropIslandPlacement.pillSize
    return model.placement.frame(
      for: size, near: NSPoint(x: mouse.x, y: mouse.y + 70), room: size,
      in: NSScreen.visibleFrame(at: mouse))
  }
}
