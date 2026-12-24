import AppKit
import PangoZipCore
import SwiftUI

@main
@MainActor
struct PangoZipApp: App {
  @Environment(\.openWindow) private var openWindow
  private let isFinderWorker = ApplicationMode.isFinderWorker
  @StateObject private var worker = FinderOperationModel()
  @StateObject private var model = ArchiveBrowserModel()
  @State private var updater = ApplicationUpdater()
  @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate

  /// Переносит прежние настройки до создания интерфейса и запуска операций Finder.
  init() {
    ArchivePreferences.migrateLegacySettings()
  }

  var body: some Scene {
    Window("PangoZip", id: isFinderWorker ? "finder-operation" : "main") {
      if isFinderWorker {
        FinderOperationView(model: worker)
          .background(WindowLifecycleBridge(prepareClose: { await worker.prepareTermination() }))
          .onAppear {
            NSApp.setActivationPolicy(.accessory)
            appDelegate.prepareTermination = { await worker.prepareTermination() }
            appDelegate.services.configure(
              openArchive: { _ in }, addFiles: { _ in }, finderRequest: worker.start)
          }
      } else {
        ArchiveBrowserView(model: model, integration: appDelegate.finderIntegration)
          .frame(minWidth: 1100, minHeight: 620)
          .background(
            WindowLifecycleBridge(
              prepareClose: prepareForClosing,
              continueInBackground: { model.continueInBackground(closing: $0) },
              awayChanged: { model.isWindowAway = $0 })
          )
          .onAppear {
            appDelegate.prepareTermination = prepareForClosing
            appDelegate.reopenHiddenWindow = { model.reopenHiddenWindow() }
            appDelegate.openMainWindow = {
              if !model.reopenHiddenWindow() { openWindow(id: "main") }
            }
            // Отладочный показ строки меню не ищет обновлений.
            if !ApplicationMode.isMenuBarDemo {
              updater.start(
                isBusy: {
                  !model.canAct || !model.queuedOperations.isEmpty
                    || DropIslandController.shared.isBusy || WatchedFolderMonitor.shared.isBusy
                },
                prepareForInstallation: {
                  model.isUpdatePending = true
                  let ready = await prepareForClosing()
                  if !ready { model.isUpdatePending = false }
                  return ready
                })
            }
            appDelegate.services.configure(
              openArchive: { model.open($0) }, addFiles: model.receiveFinderFiles,
              finderRequest: model.receiveFinderRequest)
            DispatchQueue.main.async { Self.adjustCloseShortcut(NSApp.mainMenu) }
          }
          .onChange(of: updater.isInstalling) { _, installing in
            if !installing { model.isUpdatePending = false }
          }
      }
    }
    .defaultSize(width: isFinderWorker ? 560 : 1480, height: isFinderWorker ? 330 : 820)
    .windowResizability(isFinderWorker ? .contentSize : .contentMinSize)
    .restorationBehavior(isFinderWorker ? .disabled : .automatic)
    .commands {
      ArchiveCommands(model: model)
      CommandGroup(replacing: .appInfo) {
        if !isFinderWorker {
          Button(L10n.tr("О программе PangoZip")) { openWindow(id: "about") }
        }
      }
      CommandGroup(after: .appInfo) {
        if !isFinderWorker {
          Button(L10n.tr("Проверить обновления…"), action: updater.checkForUpdates)
            .disabled(!updater.canCheckForUpdates || updater.isInstalling)
        }
      }
    }
    Window(L10n.tr("О программе PangoZip"), id: "about") {
      if !isFinderWorker { AboutPangoZipView() }
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .defaultPosition(.center)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    Settings {
      if !isFinderWorker {
        ArchiveSettingsView(integration: appDelegate.finderIntegration, updater: updater)
      }
    }
    // Значок в строке меню показывает, что PangoZip работает в фоне ради острова.
    // Значок PangoZip в строке меню — PangoZipStatusItem: в нём же показывается ход операций.
  }

  private func prepareForClosing() async -> Bool {
    if updater.isUpdatePending && ApplicationUpdater.hasBlockingProcesses {
      let alert = NSAlert()
      alert.messageText = L10n.tr("Обновление ожидает завершения работы")
      alert.informativeText = L10n.tr(
        "Дождитесь завершения фоновых операций с архивами и повторите выход.")
      alert.addButton(withTitle: L10n.tr("OK"))
      alert.runModal()
      return false
    }
    return await model.requestTermination()
  }

  /// Освобождает ⌘W для закрытия архива, оставляя закрытие окна на ⌘⇧W.
  private static func adjustCloseShortcut(_ menu: NSMenu?) {
    for item in menu?.items ?? [] {
      if item.action == #selector(NSWindow.performClose(_:)), item.keyEquivalent == "w" {
        item.keyEquivalentModifierMask = [.command, .shift]
      }
      adjustCloseShortcut(item.submenu)
    }
  }
}

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
  let services = FinderServices()
  let finderIntegration = FinderIntegrationModel()
  private var finderSetupTask: Task<Void, Never>?
  var prepareTermination: (() async -> Bool)?
  /// Возвращает окно, спрятанное на время фоновой операции; false — такого окна нет.
  var reopenHiddenWindow: (() -> Bool)?
  /// Открывает главное окно из меню значка в строке меню.
  var openMainWindow: (() -> Void)?
  private var defaultsObserver: NSObjectProtocol?
  private var terminationPending = false

  /// Регистрирует Services только у основного приложения, чтобы worker не перехватывал команды.
  func applicationDidFinishLaunching(_ notification: Notification) {
    AppearanceMode.apply()
    if ApplicationMode.isFinderWorker {
      NSApp.setActivationPolicy(.accessory)
      #if DEBUG
        MenuBarDemo.startIfRequested()
        if ApplicationMode.isMenuBarDemo {
          // Окну фонового процесса в отладочном показе нечего показывать.
          ApplicationMode.workerShowsIsland = true
          DispatchQueue.main.async {
            for window in NSApp.windows where !(window is NSPanel) { window.orderOut(nil) }
          }
        }
      #endif
    } else if ApplicationMode.isMenuBarDemo {
      // Отладочный показ: только значок, без Services, острова и слежения за папками,
      // чтобы проверочная сборка не трогала настоящие файлы.
      setUpStatusItem()
      #if DEBUG
        MenuBarDemo.startIfRequested()
      #endif
      DispatchQueue.main.async {
        for window in NSApp.windows where !(window is NSPanel) { window.orderOut(nil) }
      }
    } else {
      NSApp.servicesProvider = services
      NSUpdateDynamicServices()
      finderSetupTask = Task { await finderIntegration.prepare() }
      DropIslandController.shared.applySettings()
      WatchedFolderMonitor.shared.reload()
      setUpStatusItem()
      // Исходные программы для архивов запоминаются до того, как пользователь что-то изменит.
      // Модель опрашивает систему о каждом типе архива, поэтому нужна только при первом запуске.
      if ArchiveAssociationSnapshotStore().initial == nil {
        ArchiveAssociationsModel().captureInitialSnapshotIfNeeded()
      }
      hideWindowsAfterLoginLaunch()
    }
  }

  /// Значок PangoZip в строке меню: виден, пока остров или слежение за папками держат
  /// программу в фоне, и всегда, пока в нём идёт операция, своя или фонового процесса Finder.
  private func setUpStatusItem() {
    let statusItem = PangoZipStatusItem.shared
    statusItem.showsWhenIdle = { DropIslandSettings.isEnabled || WatchedFolderMonitor.isActive }
    statusItem.makeMenu = { [weak self] in
      PangoZipStatusItem.applicationMenu { self?.openMainWindow?() }
    }
    statusItem.update()
    RemoteProgressReceiver.shared.start()
    defaultsObserver = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { PangoZipStatusItem.shared.update() }
    }
  }

  /// При автозапуске со входом в систему окно не нужно: остаются значок в строке меню и остров.
  private func hideWindowsAfterLoginLaunch() {
    let event = NSAppleEventManager.shared().currentAppleEvent
    guard event?.eventID == AEEventID(kAEOpenApplication),
      event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        == AEEventID(keyAELaunchedAsLogInItem)
    else { return }
    DispatchQueue.main.async {
      for window in NSApp.windows where window.isVisible && !(window is NSPanel) {
        window.performClose(nil)
      }
    }
  }

  /// Возвращение из системных настроек обновляет статус расширения без повторной регистрации.
  func applicationDidBecomeActive(_ notification: Notification) {
    if !ApplicationMode.isFinderWorker { finderIntegration.refreshEnabledState() }
  }

  /// Нажатие на значок в Dock возвращает окно, которое спрятали на время операции.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool)
    -> Bool
  {
    guard !flag, reopenHiddenWindow?() == true else { return true }
    return false
  }

  /// Позволяет доставлять URL до готовности SwiftUI: сервис сохраняет их в очереди.
  func application(_ application: NSApplication, open urls: [URL]) {
    services.deliverOpenURLs(urls)
  }

  /// С островом или слежением за папками приложение остаётся в фоне; иначе завершается с последним окном.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Фоновый процесс прячет окно, пока ход операции показывает остров: это не повод завершаться.
    if ApplicationMode.isFinderWorker { return !ApplicationMode.workerShowsIsland }
    return !DropIslandSettings.isEnabled && !WatchedFolderMonitor.isActive
  }

  /// Откладывает системное завершение до асинхронной очистки и ответа о рабочих копиях.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if ApplicationMode.isFinderWorker && ApplicationMode.workerFinished { return .terminateNow }
    guard let prepareTermination else { return .terminateNow }
    if !terminationPending {
      terminationPending = true
      Task { @MainActor in
        self.finderSetupTask?.cancel()
        await self.finderSetupTask?.value
        let allowed = await prepareTermination()
        if allowed && !ApplicationMode.isFinderWorker {
          await DropIslandController.shared.prepareTermination()
          await WatchedFolderMonitor.shared.prepareTermination()
        }
        self.terminationPending = false
        NSApp.reply(toApplicationShouldTerminate: allowed)
      }
    }
    return .terminateLater
  }
}

struct WindowLifecycleBridge: NSViewRepresentable {
  let prepareClose: @MainActor () async -> Bool
  /// true — окно спрятано вместо закрытия, потому что операция продолжается в фоне.
  var continueInBackground: (@MainActor (NSWindow) -> Bool)?
  /// Окно свёрнуто или спрятано (true) либо снова перед пользователем (false).
  var awayChanged: (@MainActor (Bool) -> Void)?

  /// Создаёт невидимый мост, который подключит перехват закрытия к настоящему окну.
  func makeNSView(context: Context) -> HostView {
    let view = HostView()
    updateNSView(view, context: context)
    return view
  }

  /// Передаёт актуальные функции уже установленному мосту окна.
  func updateNSView(_ nsView: HostView, context: Context) {
    nsView.prepareClose = prepareClose
    nsView.continueInBackground = continueInBackground
    nsView.awayChanged = awayChanged
  }

  @MainActor
  final class HostView: NSView {
    var prepareClose: (@MainActor () async -> Bool)?
    var continueInBackground: (@MainActor (NSWindow) -> Bool)?
    var awayChanged: (@MainActor (Bool) -> Void)?
    private var proxy: CloseDelegate?
    private var observers: [NSObjectProtocol] = []
    /// Устанавливает делегата один раз и сохраняет прежний делегат для событий SwiftUI.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window, proxy == nil else { return }
      let proxy = CloseDelegate(
        previous: window.delegate,
        prepare: { [weak self] in await self?.prepareClose?() ?? true },
        continueInBackground: { [weak self] in self?.continueInBackground?($0) ?? false })
      self.proxy = proxy
      window.delegate = proxy
      observeVisibility(of: window)
      if !ApplicationMode.isFinderWorker {
        // Шапка окна всегда тёмно-синяя, поэтому стекло и значки панели рисуются для тёмного фона.
        window.standardWindowButton(.closeButton)?.superview?.superview?.appearance =
          NSAppearance(named: .darkAqua)
      }
      if !ApplicationMode.isFinderWorker,
        UserDefaults.standard.integer(forKey: "archiveTableLayoutVersion") < 2
      {
        let visible = window.screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1520, height: 920)
        window.setContentSize(
          NSSize(width: min(1480, visible.width - 40), height: min(820, visible.height - 80)))
        window.center()
        UserDefaults.standard.set(2, forKey: "archiveTableLayoutVersion")
      }
    }

    /// Сообщает, когда окно уходит с экрана и возвращается: тогда ход операции
    /// переезжает на остров и обратно.
    private func observeVisibility(of window: NSWindow) {
      guard awayChanged != nil else { return }
      let center = NotificationCenter.default
      let away: [(Notification.Name, Bool)] = [
        (NSWindow.didMiniaturizeNotification, true),
        (NSWindow.didDeminiaturizeNotification, false),
        (NSWindow.didBecomeKeyNotification, false),
      ]
      observers = away.map { name, isAway in
        center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.awayChanged?(isAway) }
        }
      }
    }
  }

  @MainActor
  final class CloseDelegate: NSObject, NSWindowDelegate {
    // Неизменяемая ссылка передаётся обратно Objective-C для штатного делегата SwiftUI.
    nonisolated(unsafe) private let previous: NSWindowDelegate?
    private let prepare: @MainActor () async -> Bool
    private let continueInBackground: @MainActor (NSWindow) -> Bool
    private var pending = false
    private var allowed = false

    /// Удерживает прежний делегат и асинхронную проверку закрытия до уничтожения окна.
    init(
      previous: NSWindowDelegate?, prepare: @escaping @MainActor () async -> Bool,
      continueInBackground: @escaping @MainActor (NSWindow) -> Bool = { _ in false }
    ) {
      self.previous = previous
      self.prepare = prepare
      self.continueInBackground = continueInBackground
    }

    /// Отклоняет первое закрытие; повторяет его только после успешной асинхронной подготовки.
    /// Во время долгой операции окно только прячется, а операция идёт дальше.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
      if allowed { return true }
      guard !pending else { return false }
      if continueInBackground(sender) { return false }
      pending = true
      Task { @MainActor in
        allowed = await prepare()
        pending = false
        if allowed { sender.performClose(nil) }
      }
      return false
    }

    /// Сохраняет объявленные прежним делегатом необязательные методы протокола Objective-C.
    override nonisolated func responds(to selector: Selector!) -> Bool {
      MainActor.assumeIsolated {
        super.responds(to: selector) || previous?.responds(to: selector) == true
      }
    }

    /// Передаёт неперехваченные события прежнему делегату SwiftUI.
    override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
      previous
    }
  }
}
