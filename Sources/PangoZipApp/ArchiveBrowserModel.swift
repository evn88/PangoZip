import AppKit
import Foundation
import PangoZipCore
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ArchiveBrowserModel: ObservableObject {
  enum LoadState: Equatable { case idle, loading, loaded, failed }
  fileprivate enum Operation {
    case open(URL)
    case preview(ArchiveEntry)
    case external(ArchiveEntry)
    case nested(ArchiveEntry, String)
    case back
    case edit(ArchiveEntry)
    case add([URL], String)
    case delete([String])
    case save
    case autosave([ArchiveEdit])
    case undo
    case create([URL], ArchiveCreationChoice)
    case extract([URL])
    case export([String], URL)
    case verify

    /// Операции, ход которых показывается в Dock и о завершении которых приходит уведомление.
    var feedbackKind: OperationKind? {
      switch self {
      case .create: .create
      case .extract, .export: .extract
      case .add, .delete, .save, .autosave, .undo: .modify
      case .verify: .verify
      case .open, .preview, .external, .nested, .back, .edit: nil
      }
    }

    /// Долгие операции, ход которых виден вне окна, когда окно закрыто или свёрнуто.
    /// Автосохранение идёт незаметно и не должно поднимать остров.
    var showsOutsideWindow: Bool {
      if case .autosave = self { return false }
      return feedbackKind != nil
    }
  }

  private enum IncomingRequest {
    case open(URL, String)
    case files([URL])
    case finder(FinderRequest)
  }

  struct QueuedOperation: Identifiable {
    let id = UUID()
    let title: String
    fileprivate let operation: Operation
    fileprivate let sessionID: UUID
  }
  @Published private(set) var queuedOperations: [QueuedOperation] = []
  @Published private(set) var isQueuePaused = false
  @Published var isUpdatePending = false
  @Published private(set) var hasUndo = false

  func enqueueExtraction(paths: [String], to directory: URL) {
    guard !paths.isEmpty else { return }
    enqueue(.export(paths, directory), title: L10n.tr("Извлечь…") + " " + Self.summary(of: paths))
  }

  /// Первые имена и общее число: перечень тысяч путей не поместился бы ни в строку, ни в подсказку.
  private static func summary(of paths: [String]) -> String {
    let limit = 5
    let names = paths.prefix(limit).joined(separator: ", ")
    return paths.count > limit ? names + "… (" + paths.count.formatted() + ")" : names
  }

  func removeQueuedOperation(_ id: UUID) {
    queuedOperations.removeAll { $0.id == id }
    if queuedOperations.isEmpty {
      isQueuePaused = false
      drainIncomingRequests()
    }
  }

  func clearQueuedOperations() {
    queuedOperations.removeAll()
    isQueuePaused = false
    drainIncomingRequests()
  }

  func resumeQueuedOperations() {
    guard canAct else { return }
    isQueuePaused = false
    failedOperation = nil
    errorMessage = nil
    drainIncomingRequests()
  }

  private func enqueue(_ operation: Operation, title: String) {
    guard canQueueOperations, let session else { return }
    queuedOperations.append(
      QueuedOperation(title: title, operation: operation, sessionID: session.id))
    drainIncomingRequests()
  }

  private struct ParentLocation {
    let session: ArchiveSession
    let password: String
    let selectedPaths: Set<String>
    let searchText: String
    let activeEdits: [ArchiveEdit]
    let hasUndo: Bool
  }
  @Published private var parentLocations: [ParentLocation] = []
  @Published private(set) var session: ArchiveSession?
  /// Строки таблицы. Номер растёт с каждой заменой: таблица узнаёт о ней без сравнения деревьев.
  struct VisibleContents {
    let roots: [ArchiveNode]
    let filter: ArchiveListFilter
    let revision: Int
  }
  @Published private(set) var visibleContents = VisibleContents(
    roots: [], filter: ArchiveListFilter(query: "", hidesSystemFiles: false), revision: 0)
  /// Настройка «Скрывать служебные файлы систем».
  var hidesSystemFiles = ArchivePreferences.hidesSystemFiles {
    didSet { refreshVisibleContents() }
  }
  /// Список такого размера отбирается быстрее, чем обновляется экран.
  private static let immediateSearchLimit = 5_000
  private var searchTask: Task<Void, Never>?
  @Published private(set) var itemDetailsByPath: [String: ArchiveItemDetails] = [:]
  @Published private(set) var areFolderDetailsLoading = false
  private(set) var itemDetailsRevision = 0
  @Published private(set) var loadState: LoadState = .idle
  @Published private(set) var isBusy = false
  @Published private(set) var isExporting = false
  @Published private(set) var isClosing = false
  @Published private(set) var isMaterializing = false
  @Published private(set) var previewURL: URL?
  @Published private(set) var errorMessage: String?
  let progress = OperationProgressState()
  @Published private(set) var operationMessage: String?
  @Published private(set) var activeEdits: [ArchiveEdit] = []
  @Published var selectedPaths: Set<String> = [] { didSet { selectionChanged() } }
  @Published var searchText = "" { didSet { refreshVisibleContents() } }
  @Published var password = ""
  @Published var isPasswordPromptPresented = false
  @Published private(set) var showsPreview = true
  /// Открыта ли панель «Быстрый просмотр»: ей нужен извлечённый файл и при скрытой боковой панели.
  private(set) var isQuickLookOpen = false
  private var wantsPreview: Bool { showsPreview || isQuickLookOpen }
  @Published private(set) var searchFocusToken = UUID()
  @Published var checksums: ChecksumsModel?
  /// Файлы и папки будущего архива; nil — черновик нового архива не начат.
  @Published private(set) var draft: [URL]?
  @Published var draftSelection: Set<URL> = []
  /// Пока открыто окно создания архива, другие действия ждут его закрытия.
  @Published private(set) var isCreationDialogPresented = false
  private let creationDialog = ArchiveCreationDialog()
  /// Спрашивает имя, место и параметры нового архива; nil — пользователь передумал.
  var chooseCreation: @MainActor ([URL]) async -> ArchiveCreationChoice? = { _ in nil }
  /// Спрашивает, можно ли забыть собранный черновик; в тестах подменяется.
  var confirmDiscardingDraft: @MainActor (Int) -> Bool = { count in
    let alert = NSAlert()
    alert.messageText = L10n.tr("Отказаться от нового архива?")
    alert.informativeText = L10n.tr(
      "Список из %1$@ объектов будет забыт. Сами файлы на диске не изменятся.",
      String(describing: count))
    alert.addButton(withTitle: L10n.tr("Отказаться"))
    alert.addButton(withTitle: L10n.tr("Отмена"))
    return alert.runModal() == .alertFirstButtonReturn
  }

  private let service: ArchiveService
  private var autosaveTask: Task<Void, Never>?
  private var savedCopies: [UUID: WorkingCopySnapshot] = [:]
  private var observedCopies: [UUID: WorkingCopySnapshot] = [:]
  private var failedCopies: [UUID: WorkingCopySnapshot] = [:]
  private var acceptsQueuedOperations = false
  private var actionTask: Task<Void, Never>?
  private var previewTask: Task<Void, Never>?
  /// Отменённые подготовки, которые ещё не освободили временные файлы.
  private var retiredPreviewTasks: [Int: Task<Void, Never>] = [:]
  private var closingTask: Task<Bool, Never>?
  private var previewGeneration = 0
  private var lastPreviewRequest: ContinuousClock.Instant?
  private var sessionGeneration = 0
  private var folderCalculation: Task<[String: ArchiveItemDetails], Error>?
  private var folderPublication: Task<Void, Never>?
  private var failedOperation: Operation?
  private var pendingFinderFiles: [URL] = []
  private var incomingRequests: [IncomingRequest] = []
  private var activePanel: NSOpenPanel?
  private var promiseTasks: [UUID: Task<Void, Never>] = [:]
  private var promiseTail: Task<Void, Never>?
  private var dragLeases: [UUID: Set<String>] = [:]
  private var promisePasswordReply: CheckedContinuation<String?, Never>?
  private var operationFeedbackID: UUID?
  private var exportFeedbackID: UUID?

  /// Долгая операция, ход которой показывается вне окна: вид и имя файла для острова.
  private var outsideOperation: (kind: OperationKind, title: String)?
  /// Последний созданный архив или папка распаковки: на них ведёт кнопка «Показать в Finder».
  private var lastResultURL: URL?
  /// Окно спрятано вместо закрытия, пока идёт операция; закроется, когда работа кончится.
  private weak var hiddenWindow: NSWindow?
  /// Остров и значок в строке меню — тот же показ хода, что у операций из меню Finder.
  private lazy var presenter = OperationPresenter(
    cancel: { [weak self] in self?.cancelCurrentOperation() },
    togglePause: { [weak self] in self?.toggleOperationPause() })
  /// Пауза долгой операции: движок останавливается до возобновления.
  @Published private(set) var isOperationPaused = false
  /// Окно закрыто или свёрнуто: ход операции переезжает на остров и в строку меню.
  var isWindowAway = false {
    didSet {
      guard isWindowAway != oldValue else { return }
      if !isWindowAway { hiddenWindow = nil }
      syncPresenter()
    }
  }

  /// Паузу можно поставить только долгой операции: у неё движок умеет останавливаться.
  var canPauseOperation: Bool { outsideOperation != nil }

  /// Принимает отдельный сервис, чтобы сеанс и временные файлы принадлежали этой модели.
  private let passwords: any ArchivePasswordStoring
  /// Запоминать ли введённый пароль; по умолчанию решает настройка пользователя.
  private let remembersPasswords: () -> Bool
  /// Кодировка имён, выбранная вручную для текущего архива; nil — автоопределение.
  private var nameEncodingOverride: ArchiveNameEncoding?

  init(
    service: ArchiveService = ArchiveService(),
    passwords: (any ArchivePasswordStoring)? = nil,
    remembersPasswords: @escaping () -> Bool = { KeychainArchivePasswords.isEnabled }
  ) {
    self.service = service
    self.passwords = passwords ?? KeychainArchivePasswords()
    self.remembersPasswords = remembersPasswords
    chooseCreation = { [creationDialog] items in
      await creationDialog.present(
        message: L10n.tr("Создать новый архив из добавленных файлов и папок."),
        directory: items.first?.deletingLastPathComponent(),
        archiveName: FinderSelection(urls: items).archiveName, window: NSApp.mainWindow)
    }
  }

  /// Заново открывает архив, читая имена в выбранной кодировке; nil возвращает автоопределение.
  func setNameEncoding(_ encoding: ArchiveNameEncoding?) {
    guard let url = session?.url, !isNestedArchive, canAct, queuedOperations.isEmpty else {
      return
    }
    let current = password
    run {
      guard await self.closeCurrentSession() else { return }
      self.password = current
      self.nameEncodingOverride = encoding
      await self.perform(.open(url))
    }
  }

  /// Открывает архив; без введённого пароля пробует сохранённый в Связке ключей.
  private func openSession(_ url: URL) async throws -> ArchiveSession {
    do {
      let result = try await service.open(
        url, password: password, nameEncoding: nameEncodingOverride)
      if !password.isEmpty, remembersPasswords() { passwords.save(password, for: url) }
      return result
    } catch ArchiveError.passwordRequired where password.isEmpty {
      guard let saved = passwords.password(for: url) else { throw ArchiveError.passwordRequired }
      do {
        let result = try await service.open(
          url, password: saved, nameEncoding: nameEncodingOverride)
        password = saved
        return result
      } catch {
        // Сохранённый пароль устарел: пользователь вводит новый в обычном запросе.
        throw ArchiveError.passwordRequired
      }
    }
  }

  var selectedPath: String? { selectedPaths.count == 1 ? selectedPaths.first : nil }
  var selectedEntry: ArchiveEntry? { selectedPath.flatMap { session?.entry(at: $0) } }
  var selectedItemDetails: ArchiveItemDetails? {
    guard let selectedPath else { return nil }
    if let details = itemDetailsByPath[selectedPath] { return details }
    guard let entry = selectedEntry, !entry.isDirectory else { return nil }
    return ArchiveItemDetails(entry: entry)
  }
  var canAct: Bool {
    !isUpdatePending && !isBusy && !isExporting && !isClosing && !isPasswordPromptPresented
      && activePanel == nil && !isCreationDialogPresented
  }
  var canQueueOperations: Bool {
    !isUpdatePending && !isClosing && !isExporting && !isPasswordPromptPresented
      && activePanel == nil && session != nil && (!isBusy || acceptsQueuedOperations)
  }
  var canQueueModifications: Bool {
    canQueueOperations && parentLocations.isEmpty && session?.canModify == true
  }
  var canModify: Bool { canAct && parentLocations.isEmpty && session?.canModify == true }
  var isNestedArchive: Bool { !parentLocations.isEmpty }
  /// Файл архива на диске; для вложенного архива — внешний архив, в котором он лежит.
  var archiveFileURL: URL? { parentLocations.first?.session.url ?? session?.url }

  /// Показывает файл открытого архива в Finder.
  func revealArchiveInFinder() {
    guard let url = archiveFileURL else { return }
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }
  var canNavigateBack: Bool { canAct && queuedOperations.isEmpty && isNestedArchive }
  var canUndoLastChange: Bool {
    canModify && hasUndo && activeEdits.isEmpty && queuedOperations.isEmpty
  }
  var isDrafting: Bool { draft != nil }
  var canEditDraft: Bool { canAct && isDrafting }
  /// Новый архив начинается только без ожидающих операций над текущим.
  var canStartNewArchive: Bool { canAct && queuedOperations.isEmpty }
  var canAddFiles: Bool { canQueueModifications || canEditDraft }
  var canRemoveSelection: Bool {
    isDrafting
      ? canEditDraft && !draftSelection.isEmpty
      : canQueueModifications && !selectedPaths.isEmpty
  }
  var canCreateFromDraft: Bool { canEditDraft && draft?.isEmpty == false }
  var canCloseArchive: Bool { (session != nil || isBusy || isDrafting) && !isClosing }
  var canOpenSelection: Bool {
    canAct && selectedEntry.map { !$0.isDirectory && !$0.isSymbolicLink } == true
  }
  private var listFilter: ArchiveListFilter {
    ArchiveListFilter(query: searchText, hidesSystemFiles: hidesSystemFiles)
  }

  /// Отбирает строки заново после смены запроса или настройки. В большом архиве это происходит
  /// вне главного потока, а таблица до конца поиска показывает прежние строки.
  private func refreshVisibleContents() {
    let filter = listFilter
    searchTask?.cancel()
    searchTask = nil
    guard let session, filter != visibleContents.filter else { return }
    guard session.entries.count > Self.immediateSearchLimit else {
      show((try? filter.nodes(of: session)) ?? [], matching: filter)
      return
    }
    let generation = sessionGeneration
    searchTask = Task.detached(priority: .userInitiated) { [weak self] in
      guard let roots = try? filter.nodes(of: session) else { return }
      await self?.finishSearch(roots, matching: filter, generation: generation)
    }
  }

  private func finishSearch(
    _ roots: [ArchiveNode], matching filter: ArchiveListFilter, generation: Int
  ) {
    guard generation == sessionGeneration, filter == listFilter else { return }
    searchTask = nil
    show(roots, matching: filter)
  }

  private func show(_ roots: [ArchiveNode], matching filter: ArchiveListFilter) {
    visibleContents = VisibleContents(
      roots: roots, filter: filter, revision: visibleContents.revision + 1)
  }

  /// Удерживает панель до ответа и откладывает входящие запросы на время выбора.
  func chooseArchive() {
    guard canAct else { return }
    let panel = archivePanel()
    activePanel = panel
    panel.begin { [weak self] response in
      Task { @MainActor in
        guard let self else { return }
        self.activePanel = nil
        guard response == .OK, let url = panel.url else {
          self.drainIncomingRequests()
          return
        }
        self.open(url)
      }
    }
  }

  /// При занятости сохраняет запрос в очереди; смена архива требует решения о рабочих копиях.
  func open(_ url: URL, password suppliedPassword: String = "") {
    guard canAct, queuedOperations.isEmpty else {
      incomingRequests.append(.open(url, suppliedPassword))
      return
    }
    run {
      guard await self.closeCurrentSession() else { return }
      self.password = suppliedPassword
      self.nameEncodingOverride = nil
      await self.perform(.open(url))
    }
  }

  /// Открывает выбранный архив перед добавлением файлов; отмена не меняет текущий сеанс.
  func receiveFinderFiles(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    guard canAct else {
      incomingRequests.append(.files(urls))
      return
    }
    let panel = archivePanel()
    panel.message = L10n.tr("Выберите архив, в который нужно добавить выбранные файлы и папки.")
    panel.prompt = L10n.tr("Выбрать архив")
    activePanel = panel
    panel.begin { [weak self] response in
      Task { @MainActor in
        guard let self else { return }
        self.activePanel = nil
        guard response == .OK, let url = panel.url else {
          self.drainIncomingRequests()
          return
        }
        guard self.canAct else {
          self.incomingRequests.append(.files(urls))
          return
        }
        self.run {
          guard await self.closeCurrentSession() else { return }
          self.password = ""
          self.nameEncodingOverride = nil
          self.pendingFinderFiles = urls
          await self.perform(.open(url))
        }
      }
    }
  }

  /// Для открытия нескольких архивов создаёт независимые экземпляры приложения.
  func receiveFinderRequest(_ request: FinderRequest) {
    guard canAct else {
      incomingRequests.append(.finder(request))
      return
    }
    switch request.action {
    case .open:
      guard let first = request.urls.first else { return }
      open(first)
      // Каждый архив получает независимый сеанс и собственное окно приложения.
      for url in request.urls.dropFirst() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.open(
          [url], withApplicationAt: Bundle.main.bundleURL, configuration: configuration
        ) { _, _ in }
      }
    default: FinderServices.launchWorker(request)
    }
  }

  /// Закрывает текущий архив и начинает пустой черновик, куда собираются файлы нового архива.
  func newArchive() {
    guard canStartNewArchive else { return }
    run {
      guard await self.closeCurrentSession() else { return }
      self.startDraft(with: [])
    }
  }

  /// Файлы, брошенные в окно без открытого архива: один архив открывается,
  /// всё остальное начинает или пополняет черновик нового архива.
  func receiveDroppedFiles(_ urls: [URL]) {
    let files = urls.filter(\.isFileURL)
    guard canAct, session == nil, !files.isEmpty else { return }
    if isDrafting {
      addToDraft(files)
    } else if files.count == 1, FinderSelection.isArchive(files[0]) {
      open(files[0])
    } else {
      startDraft(with: files)
    }
  }

  /// Пополняет черновик без повторов; сами файлы не копируются до создания архива.
  func addToDraft(_ urls: [URL]) {
    guard let current = draft else { return }
    let combined = FinderSelection(urls: current + urls).urls
    if combined != current { draft = combined }
  }

  /// Убирает объекты только из черновика: файлы на диске остаются нетронутыми.
  func removeFromDraft(_ urls: Set<URL>) {
    guard canEditDraft, !urls.isEmpty else { return }
    draft?.removeAll { urls.contains($0) }
    draftSelection.subtract(urls)
  }

  /// Забывает собранный список, не трогая сами файлы.
  func discardDraft() {
    draft = nil
    draftSelection = []
  }

  /// Спрашивает имя, место и параметры сжатия, затем создаёт архив и открывает его в окне.
  func createArchiveFromDraft() {
    guard canCreateFromDraft, let items = draft else { return }
    isCreationDialogPresented = true
    Task { [weak self] in
      guard let self else { return }
      let choice = await self.chooseCreation(items)
      self.isCreationDialogPresented = false
      guard let choice, self.draft != nil else {
        self.drainIncomingRequests()
        return
      }
      self.start(.create(items, choice))
    }
  }

  /// Пустой черновик закрывается молча; собранный список забывается только с согласия.
  private func confirmDraftReplacement() -> Bool {
    guard let draft, !draft.isEmpty else { return true }
    return confirmDiscardingDraft(draft.count)
  }

  private func startDraft(with urls: [URL]) {
    errorMessage = nil
    operationMessage = nil
    draftSelection = []
    draft = []
    addToDraft(urls)
  }

  /// Выбор файлов и папок для черновика нового архива.
  private func chooseFilesForDraft() {
    guard canEditDraft else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = L10n.tr("Добавить")
    activePanel = panel
    panel.begin { [weak self] response in
      Task { @MainActor in
        guard let self else { return }
        self.activePanel = nil
        if response == .OK { self.addToDraft(panel.urls) }
        self.drainIncomingRequests()
      }
    }
  }

  /// Добавляет объекты только в изменяемый сеанс после подтверждения возможной замены.
  func addDroppedFiles(_ urls: [URL], directory: String = "") {
    guard canQueueModifications, !urls.isEmpty, confirmAdding() else { return }
    enqueue(.add(urls, directory), title: L10n.tr("Добавить файлы и папки…"))
  }

  /// Фиксирует выделение до показа панели и извлекает без перезаписи существующих объектов.
  func extractSelected() {
    guard canQueueOperations, !selectedPaths.isEmpty else { return }
    let paths = selectedPaths.sorted()
    let chooser = NSOpenPanel()
    chooser.canChooseDirectories = true
    chooser.canChooseFiles = false
    chooser.canCreateDirectories = true
    chooser.prompt = L10n.tr("Извлечь")
    chooser.message =
      L10n.tr(
        "Выберите папку для выделенных файлов и папок. Существующие объекты не перезаписываются.")
    activePanel = chooser
    chooser.begin { [weak self] response in
      Task { @MainActor in
        guard let self else { return }
        self.activePanel = nil
        if response == .OK, let directory = chooser.url {
          self.enqueueExtraction(paths: paths, to: directory)
        } else {
          self.drainIncomingRequests()
        }
      }
    }
  }

  /// Ставит проверку целостности в общую очередь; вложенный архив проверяется по рабочей копии.
  func verifyArchive() {
    guard canQueueOperations else { return }
    enqueue(.verify, title: L10n.tr("Проверить архив"))
  }

  /// Открывает лист с суммами файла архива и выбранных элементов; расчёт ведёт сам лист.
  func showChecksums() {
    guard canAct, let session else { return }
    let sheet = ChecksumsModel(
      service: service, session: session, paths: selectedPaths.sorted(), password: password)
    checksums = sheet
    sheet.start()
  }

  /// Копирует внутренние пути, а не адреса временных извлечённых файлов.
  func copySelectedPaths() {
    guard !selectedPaths.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(selectedPaths.sorted().joined(separator: "\n"), forType: .string)
  }

  /// Удерживает сеанс от изменений, пока получатель перетаскивания не запросил файлы.
  func beginDragging(id: UUID, paths: [String]) {
    dragLeases[id] = Set(paths)
    updateExportState()
  }

  /// Сохраняет успешное перетаскивание до запроса файлов или истечения ожидания.
  func endDragging(id: UUID, deposited: Bool) {
    if !deposited {
      dragLeases.removeValue(forKey: id)
    } else {
      // Получатель обычно запрашивает обещанные файлы сразу после отпускания мыши.
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(120))
        self?.dragLeases.removeValue(forKey: id)
        self?.updateExportState()
      }
    }
    updateExportState()
  }

  /// Выполняет обещания последовательно; завершает ответ AppKit при успехе, ошибке и отмене.
  func fulfillPromise(
    path: String, session snapshot: ArchiveSession, to destination: URL, dragID: UUID,
    completion: PromiseCompletion
  ) {
    let id = UUID()
    let previous = promiseTail
    let task = Task { @MainActor in
      if let previous { await previous.value }
      defer {
        promiseTasks.removeValue(forKey: id)
        dragLeases[dragID]?.remove(path)
        if dragLeases[dragID]?.isEmpty == true { dragLeases.removeValue(forKey: dragID) }
        updateExportState()
      }
      do {
        try Task.checkCancellation()
        guard !isClosing, session?.id == snapshot.id else { throw ArchiveError.sessionExpired }
        await settlePreviews()
        operationMessage = L10n.tr("Извлекаем: %1$@", String(describing: path))
        while true {
          do {
            _ = try await service.exportItem(
              path, from: snapshot, to: destination, password: password, progress: progressHandler)
            break
          } catch ArchiveError.passwordRequired {
            errorMessage = ArchiveError.passwordRequired.localizedDescription
            isPasswordPromptPresented = true
            let answer = await withCheckedContinuation { promisePasswordReply = $0 }
            guard let answer else { throw CancellationError() }
            password = answer
          }
        }
        operationMessage = L10n.tr(
          "Извлечено: %1$@", String(describing: destination.lastPathComponent))
        errorMessage = nil
        completion.finish(nil)
      } catch {
        errorMessage = error is CancellationError ? nil : error.localizedDescription
        operationMessage = nil
        completion.finish(error)
      }
    }
    promiseTasks[id] = task
    promiseTail = task
    updateExportState()
  }

  /// Разрешает новые действия только после освобождения всех задач и удержаний перетаскивания.
  private func updateExportState() {
    let wasExporting = isExporting
    isExporting = !promiseTasks.isEmpty || !dragLeases.isEmpty
    if !isExporting {
      if let id = exportFeedbackID {
        exportFeedbackID = nil
        OperationFeedback.shared.finish(
          id, outcome: errorMessage.map { .failure($0) } ?? .success)
      }
      progress.current = nil
      promiseTail = nil
      drainIncomingRequests()
      if wasExporting { selectionChanged() }
    }
  }

  /// Освобождает запрос пароля до ожидания отменённых задач, чтобы завершение не зависло.
  private func settleExports() async {
    for task in promiseTasks.values { task.cancel() }
    promisePasswordReply?.resume(returning: nil)
    promisePasswordReply = nil
    dragLeases.removeAll()
    let tasks = Array(promiseTasks.values)
    for task in tasks { await task.value }
    updateExportState()
  }

  /// Запоминает папку вставки до выбора файлов и повторно проверяет возможность записи.
  func chooseFilesToAdd() {
    if isDrafting {
      chooseFilesForDraft()
      return
    }
    guard canQueueModifications else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = L10n.tr("Добавить")
    let directory = insertionDirectory
    activePanel = panel
    panel.begin { [weak self] response in
      Task { @MainActor in
        guard let self else { return }
        self.activePanel = nil
        guard response == .OK, self.canQueueModifications, self.confirmAdding() else {
          self.drainIncomingRequests()
          return
        }
        self.enqueue(.add(panel.urls, directory), title: L10n.tr("Добавить файлы и папки…"))
      }
    }
  }

  /// Не удаляет объекты с активными рабочими копиями, включая вложенные файлы.
  func deleteSelected() {
    if isDrafting {
      removeFromDraft(draftSelection)
      return
    }
    guard canQueueModifications, !selectedPaths.isEmpty else { return }
    let alert = NSAlert()
    alert.messageText = L10n.tr("Удалить выбранные объекты из архива?")
    alert.informativeText =
      L10n.tr(
        "Объектов: %1$@. Содержимое выбранных папок также будет удалено.",
        String(describing: selectedPaths.count))
    alert.alertStyle = .warning
    alert.addButton(withTitle: L10n.tr("Удалить"))
    alert.addButton(withTitle: L10n.tr("Отмена"))
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let paths = selectedPaths.sorted()
    if activeEdits.contains(where: { edit in
      paths.contains { edit.entry.path == $0 || edit.entry.path.hasPrefix($0 + "/") }
    }) {
      errorMessage = L10n.tr(
        "Сначала сохраните рабочие копии или закройте архив, выбрав «Не сохранять».")
      // «Повторить» под этим сообщением не должно запускать прежнюю неудачную операцию.
      failedOperation = nil
      return
    }
    enqueue(.delete(paths), title: L10n.tr("Удалить выбранное…") + " " + Self.summary(of: paths))
  }

  /// Открывает только один обычный файл; временная копия живёт до закрытия сеанса.
  func openSelectedExternally() {
    guard canOpenSelection, queuedOperations.isEmpty, let entry = selectedEntry else { return }
    start(.external(entry))
  }

  func navigateBack() {
    guard canNavigateBack else { return }
    start(.back)
  }

  /// Следит за адресом файла, поэтому атомарное сохранение редактора не теряет наблюдение.
  func watchWorkingCopy(_ edit: ArchiveEdit) throws {
    guard !activeEdits.contains(where: { $0.id == edit.id }) else { return }
    let snapshot = try WorkingCopySnapshot(edit.fileURL)
    activeEdits.append(edit)
    savedCopies[edit.id] = snapshot
    observedCopies[edit.id] = snapshot
    guard autosaveTask == nil else { return }
    autosaveTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self else { return }
        await self.autosaveChangedCopies()
      }
    }
  }

  /// Два одинаковых снимка подряд дают редактору закончить запись перед транзакцией архива.
  func autosaveChangedCopies() async {
    guard canModify, queuedOperations.isEmpty, !isQueuePaused else { return }
    var changed: [ArchiveEdit] = []
    for edit in activeEdits {
      guard let snapshot = try? WorkingCopySnapshot(edit.fileURL) else { continue }
      if snapshot != savedCopies[edit.id], snapshot == observedCopies[edit.id],
        snapshot != failedCopies[edit.id]
      {
        changed.append(edit)
      }
      observedCopies[edit.id] = snapshot
    }
    if !changed.isEmpty { start(.autosave(changed)) }
  }

  private func stopWatchingCopies() {
    autosaveTask?.cancel()
    autosaveTask = nil
    savedCopies.removeAll()
    observedCopies.removeAll()
    failedCopies.removeAll()
  }

  /// Создаёт рабочую копию и автоматически сохраняет изменения редактора в архив.
  func editSelected() {
    guard canModify, canOpenSelection, let entry = selectedEntry else { return }
    start(.edit(entry))
  }

  /// Записывает все зарегистрированные рабочие копии одной операцией сервиса.
  func saveWorkingCopies() {
    guard canModify, !activeEdits.isEmpty else { return }
    start(.save)
  }

  func undoLastChange() {
    guard canUndoLastChange else { return }
    start(.undo)
  }

  /// Скрытие панели отменяет материализацию, а повторный показ использует текущее выделение.
  func togglePreview() {
    showsPreview.toggle()
    if showsPreview {
      if previewURL == nil { selectionChanged() }
    } else {
      cancelPreview(preservingContent: true)
    }
  }

  /// «Быстрый просмотр» по пробелу доступен только для одного выделенного файла.
  var canQuickLook: Bool {
    guard let entry = selectedEntry else { return false }
    return !entry.isDirectory && !entry.isSymbolicLink
  }

  /// Готовит файл для панели «Быстрый просмотр» и прекращает подготовку после её закрытия.
  func setQuickLookOpen(_ isOpen: Bool) {
    guard isQuickLookOpen != isOpen else { return }
    isQuickLookOpen = isOpen
    if isOpen {
      if previewURL == nil { selectionChanged() }
    } else if !showsPreview {
      cancelPreview(preservingContent: true)
    }
  }

  /// Меняет токен даже при повторном запросе, чтобы SwiftUI снова перевёл фокус.
  func focusSearch() { searchFocusToken = UUID() }

  /// Отменяет задачи и освобождает ожидание пароля; завершение выполняют сами задачи.
  func cancelCurrentOperation() {
    checksums?.cancel()
    actionTask?.cancel()
    for task in promiseTasks.values { task.cancel() }
    promisePasswordReply?.resume(returning: nil)
    promisePasswordReply = nil
    if isExporting { isPasswordPromptPresented = false }
    dragLeases.removeAll()
    updateExportState()
    // Esc без активной подготовки не должен стирать уже показанный предпросмотр.
    cancelPreview(preservingContent: !isMaterializing)
  }

  /// Использует общий путь отмены, чтобы также освободить предпросмотр и экспорт.
  func cancelLoading() { cancelCurrentOperation() }

  /// Меняет поколение до отмены задачи, чтобы запоздалый результат не заменил предпросмотр.
  func cancelPreview(preservingContent: Bool = false) {
    if let previewTask {
      previewTask.cancel()
      retiredPreviewTasks[previewGeneration] = previewTask
    }
    previewTask = nil
    previewGeneration += 1
    // Готовый файл остаётся видимым до конца анимации; смена выделения очищает его.
    if !preservingContent { previewURL = nil }
    isMaterializing = false
  }

  /// Освобождает ожидающее обещание файла и прекращает повтор ранее неудачной операции.
  func cancelPasswordPrompt() {
    promisePasswordReply?.resume(returning: nil)
    promisePasswordReply = nil
    isPasswordPromptPresented = false
    if case .nested(_, let parentPassword) = failedOperation { password = parentPassword }
    failedOperation = nil
    errorMessage = nil
    if session == nil { loadState = .idle }
    pendingFinderFiles = []
    drainIncomingRequests()
  }

  /// Передаёт пароль ожидающему экспорту либо повторяет сохранённую операцию.
  func retryWithPassword() {
    if let reply = promisePasswordReply {
      promisePasswordReply = nil
      isPasswordPromptPresented = false
      reply.resume(returning: password)
      return
    }
    guard !isBusy, !isClosing, let operation = failedOperation else { return }
    isPasswordPromptPresented = false
    failedOperation = nil
    if case .preview(let entry) = operation {
      startPreview(entry)
    } else {
      start(operation)
    }
  }

  /// Объединяет повторные команды закрытия в одну задачу с общим результатом.
  func closeArchive() {
    guard closingTask == nil else { return }
    closingTask = Task { [weak self] in
      guard let self else { return true }
      let result = await self.shutdown(terminate: false)
      self.closingTask = nil
      return result
    }
  }

  /// Учитывает уже начатое закрытие и позволяет пользователю отменить завершение приложения.
  func requestTermination() async -> Bool {
    if let closingTask, !(await closingTask.value) { return false }
    return await shutdown(terminate: true)
  }

  /// Сохраняет тот же порядок очистки и подтверждений, что завершение приложения.
  func cleanup() async { _ = await requestTermination() }

  private var insertionDirectory: String {
    guard let path = selectedPath else { return "" }
    if selectedEntry?.isDirectory == true || selectedEntry == nil { return path }
    return path.split(separator: "/").dropLast().joined(separator: "/")
  }

  /// Не ограничивает расширения: формат содержимого проверяет архивный сервис.
  private func archivePanel() -> NSOpenPanel {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowedContentTypes = [.item]
    return panel
  }

  /// Требует явного согласия на замену совпадающих путей при добавлении.
  private func confirmAdding() -> Bool {
    let alert = NSAlert()
    alert.messageText = L10n.tr("Добавить файлы в архив?")
    alert.informativeText = L10n.tr(
      "Файлы с совпадающими именами по выбранному пути будут заменены.")
    alert.addButton(withTitle: L10n.tr("Добавить"))
    alert.addButton(withTitle: L10n.tr("Отмена"))
    return alert.runModal() == .alertFirstButtonReturn
  }

  private var progressHandler: ArchiveProgressHandler {
    { [weak self] value in await self?.receiveProgress(value) }
  }

  /// Обновляет наблюдаемое состояние только на главном акторе.
  private func receiveProgress(_ value: ArchiveProgress) {
    progress.current = value
    if presenter.isShown { syncPresenter() }
    let feedback = OperationFeedback.shared
    if operationFeedbackID == nil, exportFeedbackID == nil, isExporting {
      exportFeedbackID = feedback.begin(
        kind: .extract, subject: session?.url.lastPathComponent ?? "")
    }
    if let id = operationFeedbackID ?? exportFeedbackID {
      feedback.update(id, fraction: DockProgress.fraction(of: value))
    }
  }

  /// Итог для уведомления: ошибка, отмена или успех определяются состоянием модели после операции.
  private var feedbackOutcome: OperationOutcome {
    if Task.isCancelled || isPasswordPromptPresented { return .cancelled }
    if let errorMessage { return .failure(errorMessage) }
    return .success
  }

  /// Название архива или исходного файла, которое попадёт в уведомление.
  private func feedbackSubject(for operation: Operation) -> String {
    switch operation {
    case .create(_, let choice):
      choice.destination.lastPathComponent
    case .extract(let urls):
      urls.first?.lastPathComponent ?? ""
    default:
      session?.url.lastPathComponent ?? ""
    }
  }

  /// Сериализует пользовательские операции и после завершения продолжает очередь запросов.
  private func run(
    acceptingQueuedOperations: Bool = false, feedback: Operation? = nil,
    _ body: @escaping @MainActor () async -> Void
  ) {
    guard !isBusy, !isClosing else { return }
    acceptsQueuedOperations = acceptingQueuedOperations
    isBusy = true
    progress.current = nil
    lastResultURL = nil
    if let feedback, let kind = feedback.feedbackKind {
      operationFeedbackID = OperationFeedback.shared.begin(
        kind: kind, subject: feedbackSubject(for: feedback))
      if feedback.showsOutsideWindow {
        outsideOperation = (kind, feedbackSubject(for: feedback))
        syncPresenter()
      }
    }
    actionTask = Task { [weak self] in
      await body()
      if let self, let id = self.operationFeedbackID {
        self.operationFeedbackID = nil
        OperationFeedback.shared.finish(id, outcome: self.feedbackOutcome)
      }
      self?.finishOutsideOperation()
      self?.progress.current = nil
      self?.isBusy = false
      self?.acceptsQueuedOperations = false
      self?.actionTask = nil
      if self?.errorMessage == nil { self?.selectionChanged() }
      self?.drainIncomingRequests()
    }
  }

  // MARK: - Ход вне окна

  /// Закрытие окна посреди долгой операции не прерывает её: окно прячется, а ход показывают
  /// остров и строка меню, как у операций из Finder. Окно закроется, когда работа кончится.
  func continueInBackground(closing window: NSWindow) -> Bool {
    guard outsideOperation != nil, !isClosing else { return false }
    window.orderOut(nil)
    isWindowAway = true
    hiddenWindow = window
    return true
  }

  /// Возвращает спрятанное на время операции окно, например по нажатию на значок в Dock.
  func reopenHiddenWindow() -> Bool {
    guard let window = hiddenWindow else { return false }
    window.makeKeyAndOrderFront(nil)
    return true
  }

  func toggleOperationPause() {
    guard outsideOperation != nil else { return }
    if service.pause.isPaused { service.pause.resume() } else { service.pause.pause() }
    isOperationPaused = service.pause.isPaused
    syncPresenter()
  }

  /// Пока окно не видно, показывает ход долгой операции на острове; иначе убирает остров.
  private func syncPresenter() {
    guard isWindowAway, let outsideOperation else {
      if presenter.isShown, !isWindowAway { presenter.hide() }
      return
    }
    let stage = OperationPresenter.stage(
      kind: outsideOperation.kind, progress: progress.current, isPaused: isOperationPaused)
    presenter.update(
      stage: stage.title, fraction: stage.fraction,
      remaining: progress.current?.remainingSeconds, progress: progress.current,
      isPaused: isOperationPaused)
    presenter.show(title: outsideOperation.title)
  }

  /// Итог операции вне окна: успех недолго виден на острове, ошибка и пароль возвращают окно.
  private func finishOutsideOperation() {
    guard let finished = outsideOperation else { return }
    outsideOperation = nil
    // Пауза не должна достаться следующей операции из очереди.
    if service.pause.isPaused { service.pause.resume() }
    isOperationPaused = false
    guard presenter.isShown else { return }
    if errorMessage != nil || isPasswordPromptPresented {
      presenter.hide()
      bringBackWindow()
      return
    }
    if Task.isCancelled {
      presenter.hide()
      // Закрываем после того, как run снимет isBusy.
      Task { [weak self] in self?.closeHiddenWindowIfIdle() }
      return
    }
    // Итог показывается сразу, до запуска следующей операции из очереди: та отменит показ,
    // и его таймер не спрячет её ход.
    let url = lastResultURL
    let shown = presenter.presentResult(
      title: url?.lastPathComponent ?? finished.title, url: url)
    Task { [weak self] in
      await shown?.value
      self?.closeHiddenWindowIfIdle()
    }
  }

  /// Пользователь закрыл окно во время работы: закрываем его по-настоящему, когда очередь пуста.
  private func closeHiddenWindowIfIdle() {
    guard let window = hiddenWindow, !isBusy, queuedOperations.isEmpty, !window.isVisible else {
      return
    }
    hiddenWindow = nil
    window.performClose(nil)
  }

  /// Возвращает окно, где можно ввести пароль или прочитать ошибку.
  private func bringBackWindow() {
    let window =
      hiddenWindow ?? NSApp.windows.first { $0.isMiniaturized && !($0 is NSPanel) }
    hiddenWindow = nil
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Извлекает один запрос за раз; запущенное действие само продолжит обработку очереди.
  private func drainIncomingRequests() {
    guard canAct else { return }
    while !queuedOperations.isEmpty {
      guard !isQueuePaused else { return }
      let next = queuedOperations.removeFirst()
      guard next.sessionID == session?.id else { continue }
      run(acceptingQueuedOperations: true, feedback: next.operation) {
        await self.perform(next.operation)
      }
      return
    }
    guard !incomingRequests.isEmpty else { return }
    let request = incomingRequests.removeFirst()
    switch request {
    case .open(let url, let suppliedPassword): open(url, password: suppliedPassword)
    case .files(let urls): receiveFinderFiles(urls)
    case .finder(let request): receiveFinderRequest(request)
    }
  }

  /// Запускает операцию только когда панель, пароль и экспорт не удерживают сеанс.
  private func start(_ operation: Operation) {
    guard canAct else { return }
    let acceptsQueue =
      switch operation {
      case .external, .nested, .back: false
      default: true
      }
    run(acceptingQueuedOperations: acceptsQueue, feedback: operation) {
      await self.perform(operation)
    }
  }

  /// Сохраняет остаток пакетной операции для повтора после запроса пароля.
  private func perform(_ operation: Operation) async {
    errorMessage = nil
    var retryOperation = operation
    do {
      try Task.checkCancellation()
      switch operation {
      case .open(let url):
        operationMessage = nil
        loadState = .loading
        let result = try await openSession(url)
        if Task.isCancelled {
          try await service.close(result)
          loadState = .idle
          return
        }
        await replaceSession(result)
        loadState = .loaded
        if !pendingFinderFiles.isEmpty {
          let urls = pendingFinderFiles
          pendingFinderFiles = []
          if !result.canModify {
            errorMessage = L10n.tr("Этот формат доступен только для чтения.")
          } else if confirmAdding() {
            await perform(.add(urls, ""))
            return
          }
        }
      case .create(let urls, let choice):
        let name = choice.destination.lastPathComponent
        operationMessage = L10n.tr("Создаём %1$@…", String(describing: name))
        let outcome = try await service.createArchives(
          from: urls, proposedURL: choice.destination, format: choice.options.format,
          options: choice.options, password: choice.password, separately: false,
          trashesSources: ArchivePreferences.trashesSources, progress: progressHandler)
        // Черновик выполнил свою задачу: дальше файлы добавляются уже в готовый архив.
        discardDraft()
        guard let created = outcome.urls.first else { throw ArchiveError.invalidArchive }
        lastResultURL = outcome.urls.last
        password = choice.password
        nameEncodingOverride = nil
        await perform(.open(created))
        if errorMessage == nil {
          operationMessage = L10n.tr(
            "Создан архив: %1$@", String(describing: outcome.urls.last?.lastPathComponent ?? name))
        }
        if let failure = outcome.trashFailure {
          // Архив уже создан: «Повторить» не должен создавать его второй раз.
          errorMessage = SourceTrashFailure(message: failure).localizedDescription
          failedOperation = nil
        }
        return
      case .extract(let urls):
        await settlePreviews()
        var results: [URL] = []
        let preferences = ExtractionPreferences.load()
        var trashFailure: String?
        defer {
          if preferences.revealsResult, !results.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(results)
          }
        }
        for (index, url) in urls.enumerated() {
          retryOperation = .extract(Array(urls[index...]))
          operationMessage = L10n.tr(
            "Извлекаем %1$@ из %2$@: %3$@", String(describing: index + 1),
            String(describing: urls.count), String(describing: url.lastPathComponent))
          let outcome = try await service.extractAndFinish(
            url, password: password, smartExtraction: preferences.smartExtraction,
            trashesArchive: preferences.trashesArchive, progress: progressHandler)
          results.append(outcome.url)
          lastResultURL = outcome.url
          trashFailure = trashFailure ?? outcome.trashFailure
          password = ""
        }
        operationMessage = L10n.tr("Извлечено архивов: %1$@", String(describing: results.count))
        if let trashFailure {
          operationMessage = L10n.tr(
            "Не удалось переместить архив в Корзину: %1$@", String(describing: trashFailure))
        }
      case .export(let paths, let directory):
        guard let session else { throw ArchiveError.sessionExpired }
        await settlePreviews()
        operationMessage = L10n.tr("Извлечение…")
        let results = try await service.exportSelection(
          paths, from: session, to: directory, password: password, progress: progressHandler)
        lastResultURL = results.count == 1 ? results[0] : directory
        if ExtractionPreferences.load().revealsResult {
          NSWorkspace.shared.activateFileViewerSelecting(results)
        }
        operationMessage = L10n.tr("Извлечено объектов: %1$@", String(describing: results.count))
      case .preview:
        return
      case .external(let entry):
        guard let session else { return }
        let url = try await service.materialize(entry, in: session, password: password)
        try Task.checkCancellation()
        if selectedPath == entry.path {
          if FinderSelection.isArchive(url) {
            let parentPassword = password
            password = ""
            await perform(.nested(entry, parentPassword))
            return
          }
          openInWorkspace(url)
        }
      case .nested(let entry, let parentPassword):
        guard let parent = session else { throw ArchiveError.sessionExpired }
        await settlePreviews()
        let url = try await service.materialize(entry, in: parent, password: parentPassword)
        let child = try await service.open(url, password: password)
        if Task.isCancelled {
          try await service.close(child)
          throw CancellationError()
        }
        parentLocations.append(
          ParentLocation(
            session: parent, password: parentPassword, selectedPaths: selectedPaths,
            searchText: searchText, activeEdits: activeEdits, hasUndo: hasUndo))
        activeEdits = []
        selectedPaths = []
        searchText = ""
        await replaceSession(child)
        loadState = .loaded
      case .back:
        try await restoreParent()
      case .edit(let entry):
        guard let session, session.canModify else { return }
        let edit = try await service.beginEditing(entry, in: session, password: password)
        try watchWorkingCopy(edit)
        try Task.checkCancellation()
        if selectedPath == entry.path { openInWorkspace(edit.fileURL) }
      case .add(let urls, let directory):
        guard let session, session.canModify else { return }
        await settlePreviews()
        await apply(
          try await service.add(
            urls, to: session, directory: directory, password: password,
            excludingSystemFiles: ArchivePreferences.excludesSystemFiles))
      case .delete(let paths):
        guard let session, session.canModify else { return }
        await settlePreviews()
        await apply(try await service.delete(paths, from: session, password: password))
      case .save:
        try await persistWorkingCopies(activeEdits, retainingWorkingCopies: false)
      case .autosave(let edits):
        try await persistWorkingCopies(edits, retainingWorkingCopies: true)
      case .verify:
        guard let session else { throw ArchiveError.sessionExpired }
        await settlePreviews()
        operationMessage = L10n.tr("Проверяем архив…")
        do {
          // Для вложенного архива session.url — его рабочая копия.
          try await service.testArchive(
            session.url, password: password, progress: progressHandler)
        } catch let error as ArchiveError where error != .passwordRequired {
          throw VerificationFailure(reason: error.localizedDescription)
        }
        operationMessage = L10n.tr("Архив проверен: ошибок нет")
      case .undo:
        guard let session else { throw ArchiveError.sessionExpired }
        await settlePreviews()
        operationMessage = L10n.tr("Откат последнего изменения…")
        await apply(try await service.undoLastChange(in: session, password: password))
        operationMessage = L10n.tr("Последнее изменение отменено")
      }
      if let session {
        hasUndo = (try? await service.canUndo(session)) ?? false
      } else {
        hasUndo = false
      }
      failedOperation = nil
    } catch is CancellationError {
      if case .nested(_, let parentPassword) = operation { password = parentPassword }
      progress.current = nil
      operationMessage = nil
      loadState = session == nil ? .idle : .loaded
    } catch ArchiveError.passwordRequired {
      progress.current = nil
      failedOperation = retryOperation
      operationMessage = nil
      errorMessage = ArchiveError.passwordRequired.localizedDescription
      isPasswordPromptPresented = true
      if session == nil { loadState = .failed }
    } catch {
      if case .nested(_, let parentPassword) = operation { password = parentPassword }
      progress.current = nil
      failedOperation = retryOperation
      operationMessage = nil
      errorMessage = error.localizedDescription
      if !queuedOperations.isEmpty { isQueuePaused = true }
      if session == nil { loadState = .failed }
    }
  }

  private func persistWorkingCopies(_ edits: [ArchiveEdit], retainingWorkingCopies: Bool)
    async throws
  {
    guard let session, !edits.isEmpty else { return }
    let snapshots = try Dictionary(
      uniqueKeysWithValues: edits.map {
        ($0.id, try WorkingCopySnapshot($0.fileURL))
      })
    await settlePreviews()
    operationMessage = L10n.tr("Автоматическое сохранение в архив…")
    do {
      let updated = try await service.save(
        edits, in: session, password: password, retainingWorkingCopies: retainingWorkingCopies)
      await apply(updated)
      for (id, snapshot) in snapshots {
        savedCopies[id] = snapshot
        failedCopies[id] = nil
      }
      if !retainingWorkingCopies {
        activeEdits.removeAll { edit in edits.contains { $0.id == edit.id } }
        if activeEdits.isEmpty { stopWatchingCopies() }
      }
      operationMessage = L10n.tr("Изменения сохранены в архив")
    } catch {
      for (id, snapshot) in snapshots { failedCopies[id] = snapshot }
      throw error
    }
  }

  /// Удаляет устаревшие пути выделения после изменения содержимого архива.
  func apply(_ refreshed: ArchiveSession) async {
    await replaceSession(refreshed)
    let available = (try? await service.canUndo(refreshed)) ?? false
    if session?.id == refreshed.id { hasUndo = available }
    let remaining = refreshed.existing(selectedPaths)
    if remaining == selectedPaths { selectionChanged() } else { selectedPaths = remaining }
  }

  /// Отмена завершается до замены снимка; поколение защищает также обновления с тем же UUID.
  private func replaceSession(_ refreshed: ArchiveSession?) async {
    sessionGeneration &+= 1
    let generation = sessionGeneration
    let previousCalculation = folderCalculation
    let previousPublication = folderPublication
    previousCalculation?.cancel()
    previousPublication?.cancel()
    _ = try? await previousCalculation?.value
    await previousPublication?.value
    let filter = listFilter
    let roots = await Self.nodes(of: refreshed, matching: filter)
    guard sessionGeneration == generation else { return }
    folderCalculation = nil
    folderPublication = nil
    session = refreshed
    show(roots, matching: filter)
    // Пока отбирались строки большого архива, пользователь мог изменить запрос.
    refreshVisibleContents()
    if refreshed == nil { hasUndo = false }
    itemDetailsByPath = [:]
    itemDetailsRevision &+= 1
    areFolderDetailsLoading = refreshed != nil
    guard let refreshed else { return }
    let calculation = Task.detached(priority: .userInitiated) {
      try ArchiveItemDetails.folders(in: refreshed.roots)
    }
    folderCalculation = calculation
    folderPublication = Task { [weak self] in
      let results = try? await calculation.value
      guard !Task.isCancelled, let self, self.sessionGeneration == generation else { return }
      if let results { self.itemDetailsByPath = results }
      self.itemDetailsRevision &+= 1
      self.areFolderDetailsLoading = false
      self.folderCalculation = nil
      self.folderPublication = nil
    }
  }

  /// Готовит строки до показа нового списка, чтобы архив и таблица сменились одновременно.
  private static func nodes(of session: ArchiveSession?, matching filter: ArchiveListFilter) async
    -> [ArchiveNode]
  {
    guard let session else { return [] }
    guard session.entries.count > immediateSearchLimit else {
      return (try? filter.nodes(of: session)) ?? []
    }
    return await Task.detached(priority: .userInitiated) {
      (try? filter.nodes(of: session)) ?? []
    }.value
  }

  deinit {
    searchTask?.cancel()
    folderCalculation?.cancel()
    folderPublication?.cancel()
  }

  /// Отменяет прежний предпросмотр до проверки нового выделения.
  private func selectionChanged() {
    cancelPreview()
    guard wantsPreview, !isBusy, !isExporting, !isClosing, !isPasswordPromptPresented,
      let entry = selectedEntry,
      !entry.isDirectory, !entry.isSymbolicLink
    else { return }
    startPreview(entry)
  }

  /// Проверяет поколение и идентификатор сеанса перед публикацией извлечённого файла.
  private func startPreview(_ entry: ArchiveEntry) {
    guard wantsPreview, !isBusy, !isExporting, !isClosing, let current = session else { return }
    cancelPreview()
    if failedOperation == nil {
      errorMessage = nil
    } else if case .preview = failedOperation {
      failedOperation = nil
      errorMessage = nil
    }
    let generation = previewGeneration
    let suppliedPassword = password
    isMaterializing = true
    let now = ContinuousClock.now
    // Одиночный выбор показывается сразу. При перелистывании стрелкой файл извлекается, только
    // когда выделение на нём остановилось: иначе на каждую строку запускался бы движок.
    let isBrowsing = lastPreviewRequest.map { now - $0 < .milliseconds(300) } == true
    lastPreviewRequest = now
    previewTask = Task { [weak self, service] in
      defer {
        self?.previewFinished(generation)
        self?.drainIncomingRequests()
      }
      do {
        if isBrowsing { try await Task.sleep(for: .milliseconds(150)) }
        let url = try await service.materialize(entry, in: current, password: suppliedPassword)
        try Task.checkCancellation()
        guard let self, generation == self.previewGeneration, self.session?.id == current.id else {
          return
        }
        self.previewURL = url
        self.isMaterializing = false
      } catch is CancellationError {
        return
      } catch {
        guard let self, generation == self.previewGeneration else { return }
        self.isMaterializing = false
        self.errorMessage = error.localizedDescription
        self.failedOperation = .preview(entry)
        if case ArchiveError.passwordRequired = error { self.isPasswordPromptPresented = true }
      }
    }
  }

  private func previewFinished(_ generation: Int) {
    if generation == previewGeneration { previewTask = nil }
    retiredPreviewTasks[generation] = nil
  }

  /// Дожидается отменённых материализаций до изменения или удаления временных файлов.
  private func settlePreviews() async {
    cancelPreview()
    for task in Array(retiredPreviewTasks.values) { await task.value }
  }

  /// Сохраняет ошибку запуска внешнего приложения в состоянии интерфейса.
  private func openInWorkspace(_ url: URL) {
    if !NSWorkspace.shared.open(url) {
      errorMessage = L10n.tr("Не удалось открыть файл во внешнем приложении.")
      failedOperation = nil
    }
  }

  func saveWorkingCopiesBeforeClosing() async -> Bool {
    await perform(.save)
    return !Task.isCancelled && activeEdits.isEmpty
  }

  /// Спрашивает о копиях родителя до закрытия вложенных сеансов, чтобы отмена сохраняла навигацию.
  private func confirmWorkingCopies() async -> Bool {
    guard !Task.isCancelled else { return false }
    let edits = parentLocations.first?.activeEdits ?? activeEdits
    guard edits.contains(where: { (try? WorkingCopySnapshot($0.fileURL)) != savedCopies[$0.id] })
    else { return await restoreRoot() }
    let alert = NSAlert()
    alert.messageText = L10n.tr("Сохранить рабочие копии в архив?")
    alert.informativeText =
      L10n.tr(
        "Сначала сохраните файлы во внешнем редакторе. Рабочих копий: %1$@. При выборе «Не сохранять» они будут удалены.",
        String(describing: edits.count))
    alert.addButton(withTitle: L10n.tr("Сохранить"))
    alert.addButton(withTitle: L10n.tr("Не сохранять"))
    alert.addButton(withTitle: L10n.tr("Отмена"))
    let response = alert.runModal()
    guard !Task.isCancelled else { return false }
    switch response {
    case .alertFirstButtonReturn:
      guard await restoreRoot() else { return false }
      return await saveWorkingCopiesBeforeClosing()
    case .alertSecondButtonReturn:
      return await restoreRoot()
    default:
      return false
    }
  }

  /// Закрывает только дочерний сеанс: его исходный файл принадлежит родителю.
  private func restoreParent() async throws {
    guard let parent = parentLocations.last else { return }
    await settlePreviews()
    if let session { try await service.close(session) }
    parentLocations.removeLast()
    password = parent.password
    activeEdits = parent.activeEdits
    await replaceSession(parent.session)
    selectedPaths = parent.selectedPaths
    searchText = parent.searchText
    hasUndo = parent.hasUndo
    operationMessage = nil
    loadState = .loaded
  }

  private func restoreRoot() async -> Bool {
    if case .nested(_, let parentPassword) = failedOperation { password = parentPassword }
    do {
      while !parentLocations.isEmpty { try await restoreParent() }
      return true
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
  }

  /// Не сбрасывает сеанс, если пользователь отменил закрытие или очистка завершилась ошибкой.
  private func closeCurrentSession() async -> Bool {
    await settlePreviews()
    guard !Task.isCancelled, confirmDraftReplacement(), await confirmWorkingCopies() else {
      return false
    }
    await settlePreviews()
    guard !Task.isCancelled else { return false }
    do {
      if let session { try await service.close(session) }
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
    await replaceSession(nil)
    discardDraft()
    operationMessage = nil
    activeEdits.removeAll()
    stopWatchingCopies()
    selectedPaths = []
    searchText = ""
    pendingFinderFiles = []
    errorMessage = nil
    failedOperation = nil
    isPasswordPromptPresented = false
    loadState = .idle
    return true
  }

  /// Сначала завершает экспорт и операции, затем спрашивает о рабочих копиях и удаляет сеанс.
  private func shutdown(terminate: Bool) async -> Bool {
    guard !isClosing else { return false }
    isClosing = true
    clearQueuedOperations()
    var didClose = false
    defer {
      isClosing = false
      if !terminate || !didClose { drainIncomingRequests() }
    }
    activePanel?.cancel(nil)
    creationDialog.cancel()
    checksums?.cancel()
    checksums = nil
    await settleExports()
    isPasswordPromptPresented = false
    actionTask?.cancel()
    await actionTask?.value
    await settlePreviews()
    guard confirmDraftReplacement(), await confirmWorkingCopies() else { return false }
    await settlePreviews()
    guard !Task.isCancelled else { return false }
    do {
      if let session { try await service.close(session) }
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
    await replaceSession(nil)
    discardDraft()
    operationMessage = nil
    activeEdits.removeAll()
    stopWatchingCopies()
    selectedPaths = []
    searchText = ""
    pendingFinderFiles = []
    loadState = .idle
    failedOperation = nil
    isPasswordPromptPresented = false
    errorMessage = nil
    if terminate {
      incomingRequests.removeAll()
      await service.cleanup()
    }
    didClose = true
    return true
  }
}

struct QuickLookPreview: NSViewRepresentable {
  let url: URL
  /// Передаёт Quick Look только уже извлечённый локальный файл.
  func makeNSView(context: Context) -> QLPreviewView {
    let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
    // По умолчанию Quick Look сам закрывает view вместе с окном. SwiftUI может пережить это
    // окно и снова вызвать updateNSView, а установка previewItem в закрытый view — assert и abort.
    // Поэтому закрываем view только в dismantleNSView, когда SwiftUI окончательно его убирает.
    view.shouldCloseWithWindow = false
    view.previewItem = url as NSURL
    return view
  }
  /// Обновляет тот же Quick Look view при смене файла без создания второго экземпляра.
  func updateNSView(_ nsView: QLPreviewView, context: Context) {
    guard nsView.previewItem?.previewItemURL != url else { return }
    nsView.previewItem = url as NSURL
  }
  /// Освобождает ресурсы Quick Look после того, как SwiftUI больше не будет обращаться к view.
  static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
    nsView.close()
  }
}

/// Текстовый предпросмотр в оформлении приложения. Quick Look рисует текст во внешнем процессе
/// по системной теме, поэтому при принудительно выбранном оформлении его заменяет этот вид.
struct PlainTextPreview: NSViewRepresentable {
  let url: URL
  private static let byteLimit = 1_000_000

  /// Замена нужна только текстовым файлам и только когда тема приложения отличается от системной.
  @MainActor
  static func shouldReplaceQuickLook(for url: URL) -> Bool {
    let systemIsDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    let appIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    guard systemIsDark != appIsDark else { return false }
    return UTType(filenameExtension: url.pathExtension)?.conforms(to: .text) == true
  }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    // Фон как у таблицы: белый в светлом оформлении и тёмно-синий в тёмном.
    scroll.drawsBackground = false
    if let text = scroll.documentView as? NSTextView {
      text.isEditable = false
      text.drawsBackground = false
      text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
      text.textColor = .labelColor
      text.textContainerInset = NSSize(width: 10, height: 12)
    }
    load(into: scroll, coordinator: context.coordinator)
    return scroll
  }

  func updateNSView(_ nsView: NSScrollView, context: Context) {
    load(into: nsView, coordinator: context.coordinator)
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  final class Coordinator {
    var loadedURL: URL?
  }

  /// Читает только начало файла: предпросмотр не должен загружать в память большие журналы.
  private func load(into scroll: NSScrollView, coordinator: Coordinator) {
    guard coordinator.loadedURL != url, let text = scroll.documentView as? NSTextView else {
      return
    }
    coordinator.loadedURL = url
    let handle = try? FileHandle(forReadingFrom: url)
    defer { try? handle?.close() }
    let data = (try? handle?.read(upToCount: Self.byteLimit)) ?? Data()
    text.string = String(decoding: data, as: UTF8.self)
    text.scroll(.zero)
  }
}

/// Итог проверки целостности с причиной сбоя в понятном для пользователя виде.
private struct VerificationFailure: LocalizedError {
  let reason: String
  var errorDescription: String? { L10n.tr("Проверка не пройдена: %1$@", reason) }
}
