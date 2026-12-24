import Foundation

/// Разбор технического списка 7zz (`l -slt`) прямо по байтам UTF-8.
///
/// Список на сто тысяч файлов занимает десятки мегабайт, а поля соседних записей почти не
/// отличаются. Поэтому строки создаются только для нужных значений, имена полей узнаются по
/// порядку предыдущей записи, а повторяющиеся значения (права, владелец, метод) используются снова.
struct ListingParser {
  /// Запись занимает около половины килобайта: больший список не поместился бы в памяти.
  static let maximumEntries = 1_000_000

  /// Поля, у которых есть своё место в `ArchiveEntry`; номер служит индексом в `keys`.
  private enum Field: Int, CaseIterable {
    case path, size, folder, created, modified, mode, user, group, encrypted, checksum, method
    case packedSize
    // Участвуют в разборе, но остаются и в дополнительных сведениях.
    case attributes, symbolicLink, hardLink, userID, groupID, block

    var name: String {
      switch self {
      case .path: "Path"
      case .size: "Size"
      case .folder: "Folder"
      case .created: "Created"
      case .modified: "Modified"
      case .mode: "Mode"
      case .user: "User"
      case .group: "Group"
      case .encrypted: "Encrypted"
      case .checksum: "CRC"
      case .method: "Method"
      case .packedSize: "Packed Size"
      case .attributes: "Attributes"
      case .symbolicLink: "Symbolic Link"
      case .hardLink: "Hard Link"
      case .userID: "User ID"
      case .groupID: "Group ID"
      case .block: "Block"
      }
    }

    var isAdditional: Bool { rawValue >= Field.attributes.rawValue }
  }

  private struct Key {
    let name: String
    let bytes: [UInt8]
    let isAdditional: Bool
    /// Значение поля в текущей записи; nil — поля в ней нет.
    var value: Range<Int>?
    /// Последнее значение, для которого уже создана строка.
    var cached: (range: Range<Int>, text: String)?

    init(_ name: String, isAdditional: Bool) {
      self.name = name
      bytes = Array(name.utf8)
      self.isAdditional = isAdditional && !name.lowercased().contains("password")
    }
  }

  /// Общий solid-блок 7z: упакованный размер и суммарный исходный размер его файлов.
  private struct Block {
    var files: [Int] = []
    /// nil — упакованный размер не указан ни у одного файла блока.
    var packed: UInt64?
    var unpacked: UInt64 = 0

    mutating func add(file: Int, size: UInt64, packed value: UInt64?) {
      files.append(file)
      let total = unpacked.addingReportingOverflow(size)
      unpacked = total.overflow ? .max : total.partialValue
      guard let value else { return }
      let sum = (packed ?? 0).addingReportingOverflow(value)
      packed = sum.overflow ? .max : sum.partialValue
    }
  }

  private static let icon = Array("Icon\r".utf8)
  private let bytes: UnsafeBufferPointer<UInt8>
  private var keys = Field.allCases.map { Key($0.name, isAdditional: $0.isAdditional) }
  private var lookup: [String: Int]
  /// Номера полей предыдущей записи по порядку: следующая почти всегда повторяет его.
  private var sequence: [Int] = []
  private var current: [Int] = []
  private var entries: [ArchiveEntry] = []
  private var paths: Set<String> = []
  private var blocks: [String: Block] = [:]
  private var dates = DateParser()
  private var metadata: (fields: [(key: Int, value: Range<Int>)], values: [String: String]) =
    ([], [:])

  private init(_ bytes: UnsafeBufferPointer<UInt8>) {
    self.bytes = bytes
    lookup = Dictionary(uniqueKeysWithValues: Field.allCases.map { ($0.name, $0.rawValue) })
  }

  /// Отклоняет неоднозначные поля, небезопасные пути и дубликаты.
  static func parse(_ bytes: UnsafeBufferPointer<UInt8>) throws -> [ArchiveEntry] {
    var parser = Self(bytes)
    return try parser.run()
  }

  private mutating func run() throws -> [ArchiveEntry] {
    var position = 0
    while position < bytes.count {
      let start = position
      let found = memchr(bytes.baseAddress! + start, 0x0A, bytes.count - start)
      var end = found.map { UnsafeRawPointer(bytes.baseAddress!).distance(to: $0) } ?? bytes.count
      position = end + 1
      // У «Icon\r», файла со значком папки, возврат каретки — часть имени, а не конец строки.
      if end > start, bytes[end - 1] == 0x0D, !bytes[start..<end].suffix(5).elementsEqual(Self.icon)
      {
        end -= 1
      }
      if start == end {
        try finishEntry()
      } else {
        try readField(start..<end)
      }
    }
    try finishEntry()
    shareBlocks()
    return entries
  }

  /// Строка «Имя = значение»; значение само может содержать « = ».
  private mutating func readField(_ line: Range<Int>) throws {
    var separator = line.lowerBound
    let last = line.upperBound - 3
    while separator <= last,
      bytes[separator] != 0x20 || bytes[separator + 1] != 0x3D || bytes[separator + 2] != 0x20
    { separator += 1 }
    guard separator <= last else {
      // Итоговый счётчик предупреждений 7zz (например, о PAX-заголовках bsdtar) не запись.
      let warning = "Warnings: "
      let text = string(line)
      if current.isEmpty, text.hasPrefix(warning), UInt64(text.dropFirst(warning.count)) != nil {
        return
      }
      throw ArchiveError.malformedListing
    }
    let key = index(ofKey: line.lowerBound..<separator)
    guard keys[key].value == nil else { throw ArchiveError.malformedListing }
    keys[key].value = separator + 3..<line.upperBound
    if current.count < sequence.count {
      sequence[current.count] = key
    } else {
      sequence.append(key)
    }
    current.append(key)
  }

  private mutating func index(ofKey name: Range<Int>) -> Int {
    if current.count < sequence.count {
      let expected = sequence[current.count]
      if matches(name, keys[expected].bytes) { return expected }
    }
    let text = string(name)
    if let known = lookup[text] { return known }
    keys.append(Key(text, isAdditional: true))
    lookup[text] = keys.count - 1
    return keys.count - 1
  }

  /// Завершает накопленную запись после проверки обязательных полей и безопасного пути.
  private mutating func finishEntry() throws {
    guard !current.isEmpty else { return }
    let isDirectory =
      equals(.folder, "+") || value(.attributes).map { bytes[$0].first == 0x44 } == true
    guard let rawPath = value(.path), let rawSize = value(.size),
      // WIM не заполняет размер папок; для них пустое поле означает ноль.
      let size = rawSize.isEmpty && isDirectory ? 0 : number(rawSize)
    else { throw ArchiveError.malformedListing }
    let hasSlash = isDirectory && bytes[rawPath].last == 0x2F
    let path = string(hasSlash ? rawPath.dropLast() : rawPath)
    // Повреждённый UTF-8 заменился бы знаком вопроса, и файл извлекался бы под чужим именем.
    guard path.utf8.count == (hasSlash ? rawPath.count - 1 : rawPath.count) else {
      throw ArchiveError.malformedListing
    }
    try ArchiveListing.validatePath(path)
    guard paths.insert(path).inserted else { throw ArchiveError.duplicatePath }
    guard entries.count < Self.maximumEntries else { throw ArchiveError.outputLimit }
    let mode = unixMode()
    let isSpecial = mode?.first.map { "lbcps".contains($0) } == true
    if let block = text(.block) {
      blocks[block, default: Block()].add(
        file: entries.count, size: size, packed: value(.packedSize).flatMap { number($0) })
    }
    entries.append(
      ArchiveEntry(
        path: path, size: size, isDirectory: isDirectory,
        isSymbolicLink: isSpecial || value(.symbolicLink)?.isEmpty == false
          || value(.hardLink)?.isEmpty == false,
        createdAt: value(.created).flatMap { dates.date(bytes[$0]) },
        modifiedAt: value(.modified).flatMap { dates.date(bytes[$0]) },
        permissions: mode, owner: nonempty(.user) ?? nonempty(.userID),
        group: nonempty(.group) ?? nonempty(.groupID), isEncrypted: equals(.encrypted, "+"),
        checksum: nonempty(.checksum), method: nonempty(.method),
        packedSize: value(.packedSize).flatMap { number($0) },
        additionalMetadata: additionalMetadata()))
    for key in current { keys[key].value = nil }
    current.removeAll(keepingCapacity: true)
  }

  /// Права в виде «-rw-r--r--»: отдельным полем либо последним словом атрибутов.
  private mutating func unixMode() -> String? {
    if let mode = value(.mode) {
      return mode.count >= 10 ? text(.mode) : nil
    }
    guard let attributes = value(.attributes) else { return nil }
    let word = bytes[attributes].split(separator: 0x20).last
    guard let word, word.count >= 10 else { return nil }
    // У соседних файлов атрибуты обычно совпадают целиком.
    if let permissions, matches(attributes, permissions.attributes) { return permissions.mode }
    let mode = string(word.startIndex..<word.endIndex)
    permissions = (Array(bytes[attributes]), mode)
    return mode
  }
  private var permissions: (attributes: [UInt8], mode: String)?

  /// Поля без своего места в записи. Одинаковый набор соседних записей хранится один раз.
  private mutating func additionalMetadata() -> [String: String] {
    let fields = current.compactMap { key -> (key: Int, value: Range<Int>)? in
      guard keys[key].isAdditional, let value = keys[key].value, !value.isEmpty else { return nil }
      return (key, value)
    }
    let isSame = fields.elementsEqual(metadata.fields) {
      $0.key == $1.key && matches($0.value, bytes[$1.value])
    }
    if isSame { return metadata.values }
    var values = [String: String](minimumCapacity: fields.count)
    for (key, _) in fields { values[keys[key].name] = text(key) }
    metadata = (fields, values)
    return values
  }

  /// Файлу из общего блока приписывается доля блока пропорционально исходному размеру: сам
  /// упакованный размер относится ко всему блоку, а не к файлу, у которого он указан.
  private mutating func shareBlocks() {
    for block in blocks.values where block.files.count > 1 {
      for index in block.files {
        var estimate: UInt64?
        if let packed = block.packed, packed < .max, block.unpacked > 0, block.unpacked < .max {
          // Целочисленно, без Double: size ≤ unpacked, поэтому частное не превышает packed.
          let product = entries[index].size.multipliedFullWidth(by: packed)
          let (share, remainder) = block.unpacked.dividingFullWidth(product)
          estimate = remainder >= block.unpacked - remainder ? share + 1 : share
        }
        entries[index] = entries[index].inSharedBlock(estimatedPackedSize: estimate)
      }
    }
  }

  // MARK: - Значения

  private func value(_ field: Field) -> Range<Int>? { keys[field.rawValue].value }

  private func equals(_ field: Field, _ text: StaticString) -> Bool {
    guard let value = value(field), value.count == text.utf8CodeUnitCount else { return false }
    return memcmp(bytes.baseAddress! + value.lowerBound, text.utf8Start, value.count) == 0
  }

  /// Отсутствующее и пустое поле означают неизвестные метаданные.
  private mutating func nonempty(_ field: Field) -> String? {
    value(field)?.isEmpty == false ? text(field) : nil
  }

  private mutating func text(_ field: Field) -> String? { text(field.rawValue) }

  /// Строка значения; повтор значения предыдущей записи возвращает уже созданную строку.
  private mutating func text(_ key: Int) -> String? {
    guard let value = keys[key].value else { return nil }
    if let cached = keys[key].cached, matches(value, bytes[cached.range]) { return cached.text }
    let text = string(value)
    keys[key].cached = (value, text)
    return text
  }

  private func string(_ range: Range<Int>) -> String {
    String(decoding: bytes[range], as: UTF8.self)
  }

  private func matches(_ range: Range<Int>, _ other: some Collection<UInt8>) -> Bool {
    range.count == other.count
      && other.withContiguousStorageIfAvailable {
        range.isEmpty
          || memcmp(bytes.baseAddress! + range.lowerBound, $0.baseAddress!, range.count) == 0
      } == true
  }

  private func number(_ range: Range<Int>) -> UInt64? {
    guard !range.isEmpty, range.count <= 19 else { return UInt64(string(range)) }
    var result: UInt64 = 0
    for byte in bytes[range] {
      guard byte >= 0x30, byte <= 0x39 else { return UInt64(string(range)) }
      result = result * 10 + UInt64(byte - 0x30)
    }
    return result
  }
}

/// Даты вида «2026-10-10 12:30:45.1234567» в текущем часовом поясе; доли секунды отбрасываются.
///
/// `DateFormatter` разбирает дату микросекунды, и на больших списках он занимал бы больше
/// времени, чем всё остальное. Поэтому он вызывается один раз на минуту, а секунды прибавляются.
private struct DateParser {
  private let formatter: DateFormatter
  private var minutes: [Int: Date] = [:]
  private var last: (minute: Int, date: Date)?

  init() {
    formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    formatter.timeZone = .current
  }

  mutating func date(_ text: Slice<UnsafeBufferPointer<UInt8>>) -> Date? {
    guard text.count >= 19 else { return nil }
    let text = UnsafeBufferPointer(rebasing: text.prefix(19))
    guard let year = digits(text, 0..<4), let month = digits(text, 5..<7),
      let day = digits(text, 8..<10), let hour = digits(text, 11..<13),
      let minute = digits(text, 14..<16), let second = digits(text, 17..<19), second < 60,
      text[4] == 0x2D, text[7] == 0x2D, text[10] == 0x20, text[13] == 0x3A, text[16] == 0x3A,
      // До 1970 года смещение поясов менялось и посреди минуты.
      year >= 1970
    else { return formatter.date(from: String(decoding: text, as: UTF8.self)) }
    let key = (((year * 100 + month) * 100 + day) * 100 + hour) * 100 + minute
    if let last, last.minute == key { return last.date + TimeInterval(second) }
    if let known = minutes[key] {
      last = (key, known)
      return known + TimeInterval(second)
    }
    let start = String(decoding: text.prefix(17), as: UTF8.self) + "00"
    guard let date = formatter.date(from: start) else { return nil }
    minutes[key] = date
    last = (key, date)
    return date + TimeInterval(second)
  }

  private func digits(_ text: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Int? {
    var result = 0
    for byte in text[range] {
      guard byte >= 0x30, byte <= 0x39 else { return nil }
      result = result * 10 + Int(byte - 0x30)
    }
    return result
  }
}
