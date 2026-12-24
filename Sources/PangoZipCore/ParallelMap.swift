import Foundation

/// Параллельная обработка массива для коротких вычислений внутри синхронного кода.
enum ParallelMap {
  /// Преобразует элементы на всех ядрах, сохраняя порядок. Небольшие массивы обрабатываются на
  /// месте: раздача заданий стоила бы дороже самой работы.
  static func map<Element, Result>(
    _ elements: [Element], minimumBatch: Int = 1, _ transform: (Element) -> Result
  ) -> [Result] {
    let batches = min(
      ProcessInfo.processInfo.activeProcessorCount * 4, elements.count / max(1, minimumBatch))
    let total = elements.count
    guard batches > 1 else { return elements.map(transform) }
    return withoutActuallyEscaping(transform) { transform in
      [Result](unsafeUninitializedCapacity: total) { buffer, count in
        // Каждая порция пишет только в свой отрезок буфера, а чтение начинается после всех порций.
        nonisolated(unsafe) let output = buffer.baseAddress!
        nonisolated(unsafe) let input = elements
        nonisolated(unsafe) let transform = transform
        DispatchQueue.concurrentPerform(iterations: batches) { batch in
          let lower = total * batch / batches
          let upper = total * (batch + 1) / batches
          for index in lower..<upper {
            (output + index).initialize(to: transform(input[index]))
          }
        }
        count = total
      }
    }
  }
}
