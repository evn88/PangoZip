import Foundation
import Synchronization

/// Запоминает объекты, которые PangoZip сам опубликовал на диске, чтобы слежение за папками
/// не принимало собственные архивы и извлечённые файлы за новые.
public final class OwnOutputRegistry: Sendable {
  private struct State {
    var items: [String: Date] = [:]
    var lastPurge = Date.distantPast
  }

  public static let shared = OwnOutputRegistry()
  private let state = Mutex(State())
  private static let lifetime: TimeInterval = 3600
  /// Уборка обходит весь реестр: при публикации тысяч файлов подряд она нужна не на каждом.
  private static let purgeInterval: TimeInterval = 60

  public init() {}

  /// Записывает путь опубликованного объекта и время от времени удаляет устаревшие записи.
  public func register(_ url: URL, now: Date = Date()) {
    let key = Self.key(url)
    state.withLock { state in
      if abs(now.timeIntervalSince(state.lastPurge)) >= Self.purgeInterval {
        state.items = state.items.filter { now.timeIntervalSince($0.value) < Self.lifetime }
        state.lastPurge = now
      }
      state.items[key] = now
    }
  }

  /// Истина, если объект опубликован самим PangoZip за последний час.
  public func contains(_ url: URL, now: Date = Date()) -> Bool {
    let key = Self.key(url)
    return state.withLock { state in
      guard let date = state.items[key] else { return false }
      return now.timeIntervalSince(date) < Self.lifetime
    }
  }

  /// Забывает путь: объект под ним так и не был опубликован.
  public func unregister(_ url: URL) {
    let key = Self.key(url)
    state.withLock { state in state.items[key] = nil }
  }

  private static func key(_ url: URL) -> String { url.standardizedFileURL.path }
}
