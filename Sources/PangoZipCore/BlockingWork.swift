import Foundation

/// Блокирующая работа с файлами и процессами вне исполнителей actor и общего пула Swift.
/// Потоков в пуле столько же, сколько ядер: чтение большого архива или ожидание движка
/// заняло бы один из них на минуты и часы, и остальные задачи программы делили бы оставшиеся.
enum BlockingWork {
  /// Выполняет замыкание на отдельном потоке. Отмена передаётся ему через `Task.isCancelled`,
  /// а возврат происходит только после его завершения: файлы к этому моменту закрыты.
  static func run<Value: Sendable>(
    priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () throws -> Value
  ) async throws -> Value {
    let task = start(priority: priority, work)
    return try await withTaskCancellationHandler {
      let value = try await task.value
      try Task.checkCancellation()
      return value
    } onCancel: {
      task.cancel()
    }
  }

  /// То же без ожидания: для работы, которая по ходу дела отдаёт промежуточные значения.
  static func start<Value: Sendable>(
    priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () throws -> Value
  ) -> Task<Value, any Error> {
    let executor = priority <= .utility ? Executor.utility : Executor.userInitiated
    return Task.detached(executorPreference: executor, priority: priority) { try work() }
  }

  /// Глобальная очередь добавляет потоки, когда её задания блокируются; пул Swift — нет.
  private final class Executor: TaskExecutor {
    static let userInitiated = Executor(.userInitiated)
    static let utility = Executor(.utility)
    private let queue: DispatchQueue

    init(_ quality: DispatchQoS.QoSClass) { queue = .global(qos: quality) }

    func enqueue(_ job: consuming ExecutorJob) {
      let job = UnownedJob(job)
      queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
  }
}
