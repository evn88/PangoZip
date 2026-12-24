import PangoZipCore
import SwiftUI

/// Ход текущей операции отдельно от модели окна. Он меняется несколько раз в секунду, и вместе
/// с ним не должны перерисовываться таблица, панель кнопок и предпросмотр.
@MainActor
final class OperationProgressState: ObservableObject {
  @Published var current: ArchiveProgress?

  /// Доля выполнения известна только после подготовки; до неё показывается индикатор ожидания.
  var fraction: Double? {
    guard let current, current.phase != .preparing else { return nil }
    return current.fraction
  }
}

/// Кольцо с процентом на кнопке очереди.
struct OperationProgressBadge: View {
  @ObservedObject var progress: OperationProgressState

  var body: some View {
    if let fraction = progress.fraction {
      OperationProgressRing(fraction: fraction)
      Text("\(Int((fraction * 100).rounded(.down)))%").monospacedDigit().foregroundStyle(.white)
    } else {
      ProgressView().controlSize(.small)
    }
  }
}

/// Скорость и оценка оставшегося времени: долгую операцию видно без открытия очереди.
struct OperationTimingView: View {
  @ObservedObject var progress: OperationProgressState

  var body: some View {
    if let progress = progress.current,
      [.compressing, .verifying, .extracting].contains(progress.phase)
    {
      if let speed = progress.bytesPerSecond {
        Text(ProgressFormatting.speed(speed)).monospacedDigit().lineLimit(1)
          .foregroundStyle(.secondary).help(L10n.tr("Средняя скорость"))
      }
      if progress.remainingSeconds != nil {
        Label(
          ProgressFormatting.eta(progress.remainingSeconds, phase: progress.phase),
          systemImage: "hourglass"
        )
        .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
        .help(L10n.tr("Осталось на этапе"))
      }
      if progress.isYielding { YieldingBadge() }
    }
  }
}

/// Полоса прогресса в списке операций.
struct CurrentOperationProgress: View {
  @ObservedObject var progress: OperationProgressState

  var body: some View {
    if let progress = progress.current {
      OperationProgressView(progress: progress, isCompact: true).tint(Brand.goldInk)
    } else {
      ProgressView().progressViewStyle(.linear).tint(Brand.goldInk)
    }
  }
}
