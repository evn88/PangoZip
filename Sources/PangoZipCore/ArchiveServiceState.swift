import Foundation

extension ArchiveService {
  struct Descriptor: Sendable {
    let format: String
    var canModify: Bool
    let isMultipart: Bool
    let volumeCount: Int
    let contents: ArchiveContents
    var entries: [ArchiveEntry] { contents.entries }
  }

  struct EncryptionPolicy: Sendable {
    let enabled: Bool
    let zipMethod: String
    /// Сохраняет признак шифрования и метод ZIP, чтобы изменение не ослабляло защиту архива.
    init(format: String, entries: [ArchiveEntry], password: String) {
      enabled = entries.contains(where: \.isEncrypted) || (format == "7z" && !password.isEmpty)
      let methods = entries.filter(\.isEncrypted).compactMap(\.method).joined(separator: " ")
      zipMethod =
        methods.contains("AES-256")
        ? "AES256"
        : methods.contains("AES-192")
          ? "AES192" : methods.contains("AES-128") ? "AES128" : "ZipCrypto"
    }
  }

  struct UndoState: Sendable {
    let url: URL
    let fingerprint: FileFingerprint
    let digest: Data
    let descriptor: Descriptor
  }

  struct SessionState: Sendable {
    let url: URL
    /// Файл, который читает движок: сам архив либо его копия с именами в UTF-8.
    let source: URL
    let nameEncoding: ArchiveNameEncoding?
    var fingerprint: FileFingerprint
    var digest: Data?
    var descriptor: Descriptor
    let encryption: EncryptionPolicy
    var entries: [String: ArchiveEntry] { descriptor.contents.index }
    var cache: [String: URL] = [:]
    var edits: [UUID: ArchiveEdit] = [:]
    var undo: UndoState?
  }
}
