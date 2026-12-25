import AppKit
import PangoZipCore

/// Где появляется остров: под строкой меню, у правого края экрана или рядом с курсором.
enum DropIslandPlacement: String, CaseIterable, Identifiable {
  case top, edge, cursor

  var id: String { rawValue }

  var title: String {
    switch self {
    case .top: L10n.tr("Сверху")
    case .edge: L10n.tr("Справа")
    case .cursor: L10n.tr("У курсора")
    }
  }

  // Размеры одинаковы во всех положениях: от места зависит только точка привязки острова.
  /// Размер ярлычка, который виден, пока курсор далеко.
  static let labelSize = CGSize(width: 138, height: 32)
  /// Размер раскрытой площадки для броска.
  static let openSize = CGSize(width: 340, height: 168)
  static let pillSize = CGSize(width: 370, height: 64)

  /// Прямоугольник острова на экране. У курсора остров встаёт центром в `point`, но так, чтобы
  /// площадь `room` вокруг него целиком помещалась в видимую часть экрана.
  func frame(for size: CGSize, near point: NSPoint, room: CGSize, in visible: NSRect) -> NSRect {
    let origin: NSPoint
    switch self {
    case .top:
      origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - 6 - size.height)
    case .edge:
      origin = NSPoint(x: visible.maxX - 8 - size.width, y: visible.midY - size.height / 2)
    case .cursor:
      let center = NSPoint(
        x: min(
          max(point.x, visible.minX + room.width / 2 + 12), visible.maxX - room.width / 2 - 12),
        y: min(
          max(point.y, visible.minY + room.height / 2 + 12), visible.maxY - room.height / 2 - 12))
      origin = NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
    }
    return NSRect(origin: origin, size: size)
  }
}

/// Что делает остров с идущей операцией: остаётся на экране или сам уходит в строку меню.
enum DropIslandProgressMode: String, CaseIterable, Identifiable {
  case keep, menuBar

  var id: String { rawValue }

  var title: String {
    switch self {
    case .keep: L10n.tr("Оставлять остров на экране")
    case .menuBar: L10n.tr("Через несколько секунд убирать в строку меню")
    }
  }

  /// Сколько остров виден до ухода в строку меню: хватает, чтобы увидеть, что операция началась.
  static let menuBarDelay: Duration = .seconds(6)
}

@MainActor
enum DropIslandSettings {
  static let enabledKey = "dropIslandEnabled"
  static let progressModeKey = "dropIslandProgressMode"
  static let placementKey = "dropIslandPlacement"
  static let usesDefaultFolderKey = "dropIslandUsesDefaultFolder"
  static let defaultFolderKey = "dropIslandDefaultFolder"

  static var isEnabled: Bool {
    UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
  }

  /// Читает настройку из домена основного приложения: у фонового процесса Finder свой домен.
  static var progressMode: DropIslandProgressMode {
    DropIslandProgressMode(rawValue: sharedDefaults.string(forKey: progressModeKey) ?? "") ?? .keep
  }

  /// Место острова тоже читается из домена основного приложения.
  static var placement: DropIslandPlacement {
    DropIslandPlacement(rawValue: sharedDefaults.string(forKey: placementKey) ?? "") ?? .top
  }

  private static var sharedDefaults: UserDefaults {
    UserDefaults(suiteName: "app.pangozip.desktop") ?? .standard
  }

  /// Папка по умолчанию действует, только если опция включена и папка существует.
  static var defaultFolder: URL? {
    let defaults = UserDefaults.standard
    guard defaults.bool(forKey: usesDefaultFolderKey),
      let path = defaults.string(forKey: defaultFolderKey), !path.isEmpty
    else { return nil }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
  }
}
