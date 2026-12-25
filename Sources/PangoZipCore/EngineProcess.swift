import Darwin
import Foundation

/// Приоритет процесса движка. Долгие операции с полосой прогресса идут классом utility:
/// система отдаёт процессор и диск интерфейсу и активным программам в первую очередь.
enum EnginePriority: Sendable {
  /// Короткие запросы, которых пользователь ждёт прямо сейчас: список архива, предпросмотр.
  case interactive
  /// Сжатие, проверка и извлечение: могут занимать минуты и часы.
  case background

  var qualityOfService: QualityOfService { self == .interactive ? .userInitiated : .utility }
  var taskPriority: TaskPriority { self == .interactive ? .userInitiated : .utility }
}

/// Один процесс конвейера; stdout каждого этапа, кроме последнего, передаётся следующему в stdin.
struct EngineStage: Sendable {
  var arguments: [String]
  /// Пароль для stdin; допустим только у первого этапа.
  var input: Data?
  var workingDirectory: URL?
}

struct EngineProcess: Sendable {
  let executableURL: URL
  /// nil — без предела: длительность операции определяет объём данных, а не часы.
  let timeout: TimeInterval?
  var priority: EnginePriority = .interactive
  /// Пауза сервиса: пока она включена, все этапы конвейера остановлены.
  var pause: EnginePause?

  /// Передаёт прогресс асинхронно; отмена дожидается завершения процесса перед возвратом ошибки.
  func run(
    arguments: [String], input: Data? = nil, outputURL: URL, limit: UInt64,
    workingDirectory: URL? = nil, progress: (@Sendable (EngineProgressUpdate) async -> Void)? = nil,
    validateOutput: (@Sendable () throws -> Void)? = nil
  ) async throws {
    try await run(
      stages: [
        EngineStage(arguments: arguments, input: input, workingDirectory: workingDirectory)
      ], outputURL: outputURL, limit: limit, progress: progress, validateOutput: validateOutput)
  }

  /// Запускает конвейер; прогресс читается из stderr первого этапа, которому известен полный объём.
  func run(
    stages: [EngineStage], outputURL: URL, limit: UInt64,
    progress: (@Sendable (EngineProgressUpdate) async -> Void)? = nil,
    validateOutput: (@Sendable () throws -> Void)? = nil
  ) async throws {
    let (updates, continuation) = AsyncStream<EngineProgressUpdate>.makeStream(
      bufferingPolicy: .bufferingNewest(8))
    let relay: (@Sendable (EngineProgressUpdate) -> Void)?
    if progress != nil {
      relay = { @Sendable value in _ = continuation.yield(value) }
    } else {
      relay = nil
    }
    let job = BlockingWork.start(priority: priority.taskPriority) {
      defer { continuation.finish() }
      try self.runBlocking(
        stages: stages, outputURL: outputURL, limit: limit, progress: relay,
        validateOutput: validateOutput)
    }
    try await withTaskCancellationHandler {
      for await value in updates {
        if !Task.isCancelled { await progress?(value) }
      }
      // Отмена ожидает остановки процесса и закрытия файлов перед очисткой сеанса.
      try await job.value
      try Task.checkCancellation()
    } onCancel: {
      job.cancel()
    }
  }

  /// Запущенный этап и неблокирующий канал его stderr.
  private struct Running {
    let process: Process
    let errors: FileHandle
    var parser = EngineProgressParser()
    var drained = false
  }

  /// Запускает движок без оболочки и следит за отменой, объёмом вывода и прогрессом на одном потоке.
  private func runBlocking(
    stages: [EngineStage], outputURL: URL, limit: UInt64,
    progress: (@Sendable (EngineProgressUpdate) -> Void)?,
    validateOutput: (@Sendable () throws -> Void)?
  ) throws {
    try Task.checkCancellation()
    guard !stages.isEmpty, stages.dropFirst().allSatisfy({ $0.input == nil }) else {
      throw ArchiveError.invalidOperation
    }
    _ = FileManager.default.createFile(
      atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
    let output = try FileHandle(forWritingTo: outputURL)
    defer { try? output.close() }
    var environment = ProcessInfo.processInfo.environment
    environment["LANG"] = "en_US.UTF-8"
    environment["LC_ALL"] = "en_US.UTF-8"
    var running: [Running] = []
    defer { for item in running { try? item.errors.close() } }
    // Завершение любого этапа будит цикл сразу: короткие команды не ждут следующего опроса.
    let wake = DispatchSemaphore(value: 0)
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 16)
    defer { buffer.deallocate() }
    do {
      // Process и waitUntilExit используют один поток/run loop; здесь нет async-приостановок.
      var upstream: Pipe?
      for (index, stage) in stages.enumerated() {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = stage.arguments
        process.currentDirectoryURL = stage.workingDirectory
        process.environment = environment
        process.qualityOfService = priority.qualityOfService
        process.terminationHandler = { _ in wake.signal() }
        if let upstream {
          process.standardInput = upstream
        } else if let input = stage.input {
          // Данные пишутся и канал закрывается до запуска: запись не блокируется и не получает
          // SIGPIPE, даже если движок завершится, не прочитав stdin.
          guard input.count <= EnginePassword.maximumInputBytes else {
            throw ArchiveError.invalidOperation
          }
          let pipe = Pipe()
          try pipe.fileHandleForWriting.write(contentsOf: input)
          try pipe.fileHandleForWriting.close()
          process.standardInput = pipe
        } else {
          process.standardInput = FileHandle.nullDevice
        }
        let downstream = index < stages.count - 1 ? Pipe() : nil
        process.standardOutput = downstream ?? output
        // stderr читается из канала по мере работы: строка прогресса за часы даёт мегабайты,
        // и файл с жёстким пределом обрывал бы длинные операции.
        let errors = Pipe()
        process.standardError = errors
        let consumed = upstream
        upstream = downstream
        defer {
          // Копии концов канала в этом процессе закрываются, иначе читатель не увидит конец данных.
          try? errors.fileHandleForWriting.close()
          try? consumed?.fileHandleForReading.close()
          try? downstream?.fileHandleForWriting.close()
        }
        try process.run()
        let descriptor = errors.fileHandleForReading.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        running.append(Running(process: process, errors: errors.fileHandleForReading))
      }
      let deadline = timeout.map { Date().addingTimeInterval($0) }
      var nextValidation = Date.distantPast
      // Нехватку процессора показывают только долгие операции с наблюдаемым прогрессом.
      var monitor = EngineLoadMonitor()
      let watchesLoad = priority == .background && progress != nil
      let processors = ProcessInfo.processInfo.activeProcessorCount
      var nextLoadSample = Date()
      var lastUpdate: EngineProgressUpdate?
      var stopped = false
      while running.contains(where: { $0.process.isRunning }) {
        try Task.checkCancellation()
        let paused = pause?.isPaused == true
        if paused != stopped {
          stopped = paused
          for item in running where item.process.isRunning {
            kill(item.process.processIdentifier, paused ? SIGSTOP : SIGCONT)
          }
          if !paused {
            // Замер через паузу показал бы простой движка как нехватку процессора.
            if monitor.isYielding, var update = lastUpdate {
              update.isYielding = false
              lastUpdate = update
              progress?(update)
            }
            monitor = EngineLoadMonitor()
            nextLoadSample = Date()
          }
        }
        if stopped {
          // Остановленный движок не пишет ни вывода, ни прогресса: проверять нечего.
          Thread.sleep(forTimeInterval: 0.05)
          continue
        }
        if let deadline, Date() >= deadline { throw ArchiveError.timedOut }
        guard try fileSize(output) <= limit else { throw ArchiveError.outputLimit }
        if let validateOutput, Date() >= nextValidation {
          let started = Date()
          try validateOutput()
          // Обход большого дерева не должен отнимать у движка заметную долю времени.
          nextValidation = Date().addingTimeInterval(
            max(0.1, 20 * Date().timeIntervalSince(started)))
        }
        var changed = false
        if watchesLoad, Date() >= nextLoadSample {
          nextLoadSample = Date().addingTimeInterval(EngineLoadMonitor.interval)
          let processes = running.map(\.process.processIdentifier)
          if let reading = EngineLoadMonitor.read(processes: processes) {
            changed = monitor.record(reading, processors: processors)
          }
        }
        var updates = drain(&running, buffer)
        // Смена состояния публикуется сразу: без процессора движок может долго молчать.
        if updates.isEmpty, changed, let lastUpdate { updates = [lastUpdate] }
        for var update in updates {
          update.isYielding = monitor.isYielding
          lastUpdate = update
          progress?(update)
        }
        _ = wake.wait(timeout: .now() + .milliseconds(30))
      }
      for item in running { item.process.waitUntilExit() }
      for update in drain(&running, buffer, finishing: true) { progress?(update) }
      try Task.checkCancellation()
      try validateOutput?()
      guard try fileSize(output) <= limit else { throw ArchiveError.outputLimit }
    } catch {
      for item in running { stop(item.process) }
      throw error
    }
    guard running.allSatisfy({ $0.process.terminationStatus == 0 }) else {
      let handle = try FileHandle(forReadingFrom: outputURL)
      defer { try? handle.close() }
      let outputData = try handle.read(upToCount: 65_536) ?? Data()
      let errorData = running.reduce(into: Data()) { $0.append(contentsOf: $1.parser.messages) }
      var message = String(decoding: errorData + outputData, as: UTF8.self).lowercased()
      // При вводе через stdin приглашение печатается всегда; ошибку пароля выдают другие строки.
      if stages[0].input != nil {
        message = message.replacingOccurrences(of: "enter password:", with: "")
      }
      // Слово password в пути или имени файла не должно превращать повреждение в запрос пароля.
      if ["wrong password", "enter password", "encrypted archive"].contains(where: message.contains)
      {
        throw ArchiveError.passwordRequired
      }
      if ["no space left on device", "not enough space on the disk"].contains(
        where: message.contains)
      {
        throw ArchiveError.diskFull
      }
      throw ArchiveError.invalidArchive
    }
    if let progress { progress(EngineProgressUpdate(fraction: 1)) }
  }

  /// Вычитывает накопившийся stderr всех этапов; возвращает прогресс первого этапа.
  private func drain(
    _ running: inout [Running], _ buffer: UnsafeMutableRawBufferPointer, finishing: Bool = false
  ) -> [EngineProgressUpdate] {
    var published: [EngineProgressUpdate] = []
    for index in running.indices where !running[index].drained {
      let descriptor = running[index].errors.fileDescriptor
      var updates: [EngineProgressUpdate] = []
      while true {
        let count = read(descriptor, buffer.baseAddress, buffer.count)
        if count > 0 {
          updates += running[index].parser.consume(Data(buffer[..<count]))
        } else if count == 0 {
          running[index].drained = true
          break
        } else if errno != EINTR {
          // EAGAIN: данных пока нет. После выхода процесса ждать их уже не от кого.
          break
        }
      }
      if finishing || running[index].drained { updates += running[index].parser.finish() }
      if index == 0 { published += updates }
    }
    return published
  }

  /// Размер уже открытого файла вывода: контроль объёма не ищет файл по пути при каждом опросе.
  private func fileSize(_ output: FileHandle) throws -> UInt64 {
    var status = stat()
    guard fstat(output.fileDescriptor, &status) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return UInt64(max(0, status.st_size))
  }

  /// Даёт процессу завершиться после SIGTERM, затем принудительно останавливает и ожидает выход.
  private func stop(_ process: Process) {
    guard process.isRunning else { return }
    // Остановленный на паузе процесс получит SIGTERM только после продолжения.
    kill(process.processIdentifier, SIGCONT)
    process.terminate()
    let deadline = Date().addingTimeInterval(0.5)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
  }
}
