import AppKit
import SwiftUI

@MainActor
final class DropIslandModel: ObservableObject {
  enum Phase: Equatable {
    case hidden, label, open, hot, working, done, failed
  }

  @Published var phase = Phase.hidden {
    // Смахнутый остров возвращается на своё место, а не туда, где его отпустили.
    didSet { if oldValue == .hidden, swipe != 0 { swipe = 0 } }
  }
  @Published var placement = DropIslandPlacement.top
  @Published var isExtraction = false
  @Published var title = ""
  @Published var subtitle = ""
  @Published var hint: String?
  @Published var fraction: Double?
  /// Есть ли результат, который можно показать в Finder после завершения.
  @Published var canReveal = true
  @Published var isPaused = false
  /// Насколько остров сдвинут к краю экрана жестом смахивания, в точках.
  @Published var swipe: CGFloat = 0
  var cancel: () -> Void = {}
  /// Убирает идущую операцию в строку меню; nil — смахивать нельзя.
  var minimize: (() -> Void)?
  /// Ставит операцию на паузу и снимает с неё; nil — операция паузу не поддерживает.
  var togglePause: (() -> Void)?
  private var scrollTravel: CGFloat = 0
  var reveal: () -> Void = {}
  var dismiss: () -> Void = {}

  var size: CGSize { size(for: phase) }

  /// Присваивает только новое значение: `@Published` оповещает подписчиков при любой записи,
  /// даже если значение не изменилось.
  func update<Value: Equatable>(
    _ keyPath: ReferenceWritableKeyPath<DropIslandModel, Value>, to value: Value
  ) {
    if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
  }

  /// Куда уходит смахнутый остров: к краю экрана, у которого он стоит (координаты SwiftUI).
  var swipeDirection: CGVector {
    placement == .edge ? CGVector(dx: 1, dy: 0) : CGVector(dx: 0, dy: -1)
  }

  var canSwipe: Bool { phase == .working && minimize != nil }

  /// Остров идёт за пальцами к краю и лишь слегка подаётся в обратную сторону.
  func moveSwipe(_ travel: CGFloat) {
    guard canSwipe else { return }
    swipe = travel >= 0 ? travel : max(-12, travel / 4)
  }

  /// Достаточно сдвинутый или резко брошенный остров уходит в строку меню, иначе возвращается.
  func endSwipe(predicted: CGFloat) {
    guard canSwipe else { return }
    if swipe > 36 || predicted > 110 {
      minimize?()
    } else {
      withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { swipe = 0 }
    }
  }

  /// Жест двумя пальцами по трекпаду над островом. Инерция после жеста не учитывается,
  /// а колесо мыши без точных значений остров не сдвигает.
  func scroll(_ event: NSEvent) -> Bool {
    guard canSwipe, event.hasPreciseScrollingDeltas else { return false }
    guard event.momentumPhase.isEmpty else { return true }
    // При «естественной» прокрутке значения уже совпадают с движением пальцев.
    let inverted = event.isDirectionInvertedFromDevice
    let right = inverted ? event.scrollingDeltaX : -event.scrollingDeltaX
    let up = inverted ? -event.scrollingDeltaY : event.scrollingDeltaY
    switch event.phase {
    case .began:
      scrollTravel = 0
    case .changed:
      scrollTravel += placement == .edge ? right : up
      moveSwipe(scrollTravel)
    case .ended, .cancelled:
      endSwipe(predicted: swipe)
      scrollTravel = 0
    default:
      break
    }
    return true
  }

  func size(for phase: Phase) -> CGSize {
    switch phase {
    case .hidden, .label: DropIslandPlacement.labelSize
    case .open, .hot: DropIslandPlacement.openSize
    case .working, .done, .failed: DropIslandPlacement.pillSize
    }
  }
}
