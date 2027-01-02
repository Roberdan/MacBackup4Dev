import Cocoa
import UserNotifications
import SwiftUI
import ServiceManagement

/// Main-actor isolated: every member touches AppKit or `uiState`, both of which are
/// main-thread-only. Without the annotation the class is non-Sendable and every
/// `Task`/`DispatchQueue.main.async` that captures `self` warns — the isolation was
/// always real, it just wasn't declared.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    var config: Config?
    var statusManager = StatusManager()
    private var iconManager: IconManager!
    private var pollTimer: Timer?
    private var visibleProgressTimer: Timer?
    private var updateTimer: Timer?
    private var onboardingWC: OnboardingWindowController?
    private var encryptionWC: EncryptionSetupWindowController?
    private var loginItemWC: LoginItemWindowController?
    /// Last encrypted-store error notified (said once, not every 30 s).
    private var lastStoreError: String?
    private var storeOpening = false
    private var compactingStore = false
    private var recoveryCopying = false
    private var recoveryRetryAfter = Date.distantPast
    private var lastRecoveryCompletion = ""
    private var compactRetryAfter = Date.distantPast
    private var storeRetryAfter = Date.distantPast

    /// Old snapshots deleted inside the encrypted store: give the space back to the disk
    /// (close, compact, reopen) when nothing is running. At most one attempt an hour.
    private func compactStoreIfNeeded() {
        guard let config, let setup = config.encryption.setup, !compactingStore, Date() >= compactRetryAfter,
              !DestinationMove.isMoving, destinationModel?.busy != true,
              EncryptedStore.needsCompaction(setup), EncryptedStore.isOpen(setup),
              uiState.appState == .idle || uiState.appState == .stale, !isBusyForUpdate else { return }
        compactingStore = true
        compactRetryAfter = Date().addingTimeInterval(3600)
        Log.info("Compacting the encrypted store")
        DispatchQueue.global(qos: .utility).async {
            var outcome = ""
            do {
                guard let password = EncryptedStore.readPassword(for: setup) else { throw EncryptedStore.StoreError.noPassword(setup.volume) }
                let freed = try EncryptedStore.compact(setup, password: password)
                outcome = "freed \(freed) bytes"
                if freed > 1_073_741_824 {
                    DispatchQueue.main.async {
                        self.sendNotification(title: "Spazio recuperato", body: "\(Fmt.formatBytes(freed)) tornati liberi sul disco di backup.")
                    }
                }
            } catch {
                outcome = error.localizedDescription
                // Never leave the store closed because of a compaction.
                try? EncryptedStore.ensureOpen(config)
            }
            Log.info("Compaction: \(outcome)")
            DispatchQueue.main.async { self.compactingStore = false; self.pollStatus() }
        }
    }

    /// Encrypted store: opened as soon as its disk is there, off the main thread (attaching
    /// can take a while), never more than one attempt at a time, and after a failure not
    /// again for 5 minutes (review 4.1 M1).
    private func openStoreInBackground() {
        // Not while an ejection result is on screen: after a refused eject the poll used to
        // reattach the store the user had just asked to close (2026-10-11).
        guard uiState.ejection == nil, !DestinationMove.isMoving, destinationModel?.busy != true,
              let config, let setup = config.encryption.setup, !storeOpening, Date() >= storeRetryAfter,
              !EncryptedStore.isOpen(setup), FileManager.default.fileExists(atPath: setup.container) else { return }
        storeOpening = true
        uiState.storeOpening = true
        DispatchQueue.global(qos: .utility).async {
            let failure: String?
            do { try EncryptedStore.ensureOpen(config); failure = nil }
            catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self.storeOpening = false
                self.uiState.storeOpening = false
                if let failure {
                    self.storeRetryAfter = Date().addingTimeInterval(300)
                    if self.lastStoreError != failure {
                        self.lastStoreError = failure
                        Log.error("Encrypted store: \(failure)")
                        self.sendNotification(title: "Backup cifrato non aperto", body: failure)
                    }
                } else {
                    self.lastStoreError = nil
                    self.pollStatus(forceProtection: true)
                }
            }
        }
    }
    /// A version that failed verification: never retried automatically (no hourly alarms).
    private var rejectedUpdate: String?
    /// "Aggiorna" was pressed during a backup: install when it ends, even with automatic install off.
    private var updateRequestedByHand = false
    private lazy var updateRetry = UpdateRetryGate { [weak self] version in
        self?.installUpdate(version, userInitiated: false)
    }
    /// Tree restores and undos started by the app and not finished yet: the polled state reads
    /// idle during them (no lock file), and an update would quit the app halfway.
    private var restoresInFlight = 0
    /// The "Ripristina" window's model, kept while it works even if the window is closed.
    private var restoreCenterModel: RestoreCenterModel?
    private var encryptionModel: EncryptionSetupModel?
    private var destinationWC: DestinationWindowController?
    private var destinationModel: DestinationModel?
    private var spaceLimitWC: SpaceLimitWindowController?
    private var websitesWC: WebsitesWindowController?
    /// Alive without its window: it finds the sites that need the user and the automatic copies missed.
    private lazy var websites: WebsitesModel = {
        let model = WebsitesModel()
        model.onChange = { [weak self, weak model] in
            guard let self, let model, self.uiState.websitesLine != model.menuLine else { return }
            self.uiState.websitesLine = model.menuLine
        }
        return model
    }()
    private var spaceLimitChecking = false
    private var spaceLimitWarned: Date?
    /// A NAS connected by the app for a restore is released after this long without use.
    private var lastNASUse = Date.distantPast
    private var nasConnecting = false
    private var lastNASCatchUpCheck = Date.distantPast
    private let storeProbe = StoreProbe()
    private var storeAnswering = true
    private let popover = NSPopover()
    private var outsideClickMonitor: Any?
    private var uiState: AppUIState!
    private var popoverVC: PopoverViewController!
    private var treeWindowController: TreeWindowController?
    private var snapshotPickerWC: SnapshotPickerWindowController?
    private var restoreCenterWC: RestoreCenterWindowController?
    private var lastProtectionRefresh = Date.distantPast
    private var lastPendingRefresh = Date.distantPast
    private var pendingRefreshRunning = false
    private var lastPendingCompletion = ""
    private let loginItemManager = LoginItemManager()

    func setInitialConfig(_ config: Config?) {
        self.config = config
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = false
        ProcessInfo.processInfo.disableAutomaticTermination("Menu bar app must stay alive")
        ProcessInfo.processInfo.disableSuddenTermination()
        Log.info("App launched")
        announceNewInstance()
        // Installed by a 3.x updater under the old name: rename and relaunch.
        if AutoUpdater.relocateFromLegacyName() { return }
        // Here macOS's NAS login window can appear; the scheduled CLI never asks.
        NAS.mayAskForLogin = true

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        iconManager = IconManager(statusItem: statusItem)
        iconManager.setState(.idle)

        // Create shared UI state and wire callbacks.
        uiState = AppUIState()
        wireCallbacks()

        // Setup popover with SwiftUI content.
        popoverVC = PopoverViewController(uiState: uiState)
        popover.contentViewController = popoverVC
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        statusItem.button?.action = #selector(togglePopover)
        statusItem.button?.target = self

        DispatchQueue.main.async { [weak self] in self?.deferredInit() }
    }

    // MARK: - Callbacks

    private func wireCallbacks() {
        uiState.onRequestBackup = { [weak self] in self?.handleRequestBackup() }
        uiState.onRequestRestore = { [weak self] in self?.withBackupConnected { self?.handleOpenRestoreCenter() } }
        uiState.onRequestAdvancedRestore = { [weak self] in self?.withBackupConnected { self?.handleRequestRestore() } }
        uiState.onRequestChooseSources = { [weak self] in self?.handleChooseSources() }
        uiState.onAddCoverage = { [weak self] gap in self?.handleCoverage(gap, ignore: false) }
        uiState.onIgnoreCoverage = { [weak self] gap in self?.handleCoverage(gap, ignore: true) }
        uiState.onRequestStop = { [weak self] in self?.handleStop() }
        uiState.onRequestEject = { [weak self] in self?.handleEject() }
        uiState.onRequestOpenFolder = { [weak self] in self?.withBackupConnected { self?.handleOpenFolder() } }
        uiState.onRequestQuit = { [weak self] in
            guard let self, !self.uiState.isEjecting else { return }
            self.quitClosingStore()
        }
        uiState.onSelectDisk = { [weak self] url in self?.handleSelectDisk(url) }
        uiState.onRequestUndoRestore = { [weak self] in self?.handleUndoRestore() }
        uiState.onRequestUpdate = { [weak self] in self?.handleRequestUpdate() }
        uiState.onRequestUpdateMenu = { [weak self] in self?.handleRequestUpdateMenu() }
        uiState.onRequestOnboarding = { [weak self] in self?.showOnboarding() }
        uiState.onRequestEncryption = { [weak self] in self?.showEncryptionSetup() }
        uiState.onRequestDestination = { [weak self] in self?.showDestination() }
        uiState.onRequestWebsites = { [weak self] in self?.showWebsites() }
        uiState.onSetSchedule = { [weak self] option in self?.handleSetSchedule(option) }
        uiState.onRequestScheduleMenu = { [weak self] in self?.handleRequestScheduleMenu() }
        uiState.onRequestCleanupMenu = { [weak self] in self?.handleRequestCleanupMenu() }
        uiState.onPauseCleanup = { [weak self] in self?.pauseCleanup() }
        uiState.onResumeCleanup = { [weak self] in self?.resumeCleanupByHand() }
        uiState.onStopCleanup = { [weak self] in self?.stopCleanupRest() }
        uiState.onRequestLoginItem = { [weak self] in self?.showLoginItemPreferences() }
        uiState.onSetLoginItem = { [weak self] enabled in self?.setLoginItem(enabled) }
        uiState.onRefreshLoginItem = { [weak self] in self?.refreshLoginItemStatus() }
        uiState.onRequestLoginItemSettings = { [weak self] in self?.openLoginItemSettings() }
        refreshScheduleLabel()
        refreshLoginItemStatus()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if uiState != nil { refreshLoginItemStatus() }
    }

    private func refreshLoginItemStatus() {
        uiState.updateLoginItemStatus(loginItemManager.status)
    }

    private func showLoginItemPreferences() {
        refreshLoginItemStatus()
        popover.performClose(nil)
        if loginItemWC == nil { loginItemWC = LoginItemWindowController(state: uiState) }
        loginItemWC?.showWindow(nil)
        loginItemWC?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            uiState.updateLoginItemStatus(try loginItemManager.setEnabled(enabled))
            uiState.loginItemError = nil
            Log.info("Login startup requested \(enabled): \(uiState.loginItemStatus)")
        } catch {
            refreshLoginItemStatus()
            uiState.loginItemError = error.localizedDescription
            Log.error("Login startup not changed: \(error.localizedDescription)")
        }
    }

    private func openLoginItemSettings() {
        uiState.updateLoginItemStatus(loginItemManager.openApprovalSettingsIfNeeded())
    }

    private func refreshScheduleLabel() {
        let s = ScheduleManager.scheduleStatus()
        uiState.schedule = s
        if !s.installed {
            uiState.scheduleLabel = "Off"
        } else if let mins = s.intervalMinutes {
            uiState.scheduleLabel = mins >= 60 ? "ogni \(mins / 60)h" : "ogni \(mins)min"
        } else if let hour = s.dailyHour {
            uiState.scheduleLabel = hour == 0 ? "mezzanotte" : "notte \(hour):00"
        } else {
            uiState.scheduleLabel = "On"
        }
    }

    private func handleRequestScheduleMenu() {
        guard !uiState.isEjecting else { return }
        let menu = NSMenu()
        func item(_ title: String, opt: Int?) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: #selector(scheduleMenuAction(_:)), keyEquivalent: "")
            i.target = self
            i.tag = opt ?? Int.min
            return i
        }
        menu.addItem(item("Disabilita schedule", opt: nil))
        menu.addItem(.separator())
        menu.addItem(item("Ogni ora",  opt: 60))
        menu.addItem(item("Ogni 6 ore", opt: 360))
        menu.addItem(.separator())
        menu.addItem(item("Ogni notte (00:00)", opt: 0))
        menu.addItem(item("Ogni notte (02:00)", opt: -2))
        menu.addItem(item("Ogni notte (03:00)", opt: -3))

        if let button = statusItem.button {
            menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: button.frame.height + 4),
                       in: button)
        }
    }

    @objc private func scheduleMenuAction(_ sender: NSMenuItem) {
        let opt: Int? = sender.tag == Int.min ? nil : sender.tag
        handleSetSchedule(opt)
    }

    private func handleSetSchedule(_ option: Int?) {
        guard !uiState.isEjecting else { return }
        do {
            if let opt = option {
                let plist: String
                if opt <= 0 {
                    plist = ScheduleManager.generatePlistDaily(hour: abs(opt))
                } else {
                    plist = ScheduleManager.generatePlist(intervalSeconds: opt * 60)
                }
                try ScheduleManager.installSchedule(plistContent: plist)
            } else {
                try ScheduleManager.removeSchedule()
            }
        } catch {
            sendNotification(title: "Schedule error", body: error.localizedDescription)
        }
        refreshScheduleLabel()
    }

    private func deferredInit() {
        if config == nil {
            config = try? Config.load(from: Config.defaultPath)
        }
        Log.info("Config loaded: \(config != nil ? "\(config!.source.paths.count) paths" : "none")")

        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
                Log.info("Notification auth: granted=\(granted) error=\(error?.localizedDescription ?? "none")")
            }
        }

        let ws = NSWorkspace.shared
        ws.notificationCenter.addObserver(self, selector: #selector(volumeChanged),
                                          name: NSWorkspace.didMountNotification, object: nil)
        ws.notificationCenter.addObserver(self, selector: #selector(volumeChanged),
                                          name: NSWorkspace.didUnmountNotification, object: nil)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            // Scheduled on the main run loop, so this fires on the main thread already.
            MainActor.assumeIsolated { self?.pollStatus() }
        }
        pollTimer?.tolerance = 5.0
        pollStatus()

        startUpdateSchedule()
        refreshSchedulesWhenIdle()
        refreshRecoveryAppOnDisk()
        // Only when there is no config file at all: an unreadable one is reported, never
        // replaced by the first-launch setup.
        if config == nil {
            if FileManager.default.fileExists(atPath: Config.defaultPath.path) {
                sendNotification(title: "Configurazione non leggibile",
                                 body: "Controlla \(Config.defaultPath.path): non la sovrascrivo.")
            } else {
                showOnboarding()
            }
        }
    }

    // MARK: - One copy at a time

    private static let newInstanceNote = Notification.Name("com.roberdan.macbackup4dev.new-instance")
    private static let stayNote = Notification.Name("com.roberdan.macbackup4dev.older-instance-busy")

    /// After an update (or a double launch) only one menu-bar copy may stay. The new copy
    /// says so with a distributed notification (NSRunningApplication.terminate is an Apple
    /// event that macOS can silently block, seen 2026-10-07). An older copy that is idle
    /// quits; one that is in the middle of a backup, restore or cleanup answers "busy" and
    /// the new copy quits instead. A backup running from the command line never listens.
    /// Registered with `.deliverImmediately`: AppKit suspends distributed notifications for
    /// apps that are not frontmost, which a menu-bar app never is (measured 2026-10-07).
    private func announceNewInstance() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(newerInstanceStarted(_:)), name: Self.newInstanceNote,
                           object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(olderInstanceBusy(_:)), name: Self.stayNote,
                           object: Self.myPID, suspensionBehavior: .deliverImmediately)
        center.postNotificationName(Self.newInstanceNote, object: Self.myPID, userInfo: nil, deliverImmediately: true)
    }

    private static let myPID = String(ProcessInfo.processInfo.processIdentifier)

    @objc private func newerInstanceStarted(_ note: Notification) {
        guard let sender = note.object as? String, sender != Self.myPID else { return }
        if isBusyForUpdate {
            Log.info("Newer copy (pid \(sender)) started while busy: it will quit")
            DistributedNotificationCenter.default().postNotificationName(Self.stayNote, object: sender, userInfo: nil, deliverImmediately: true)
        } else {
            Log.info("Newer copy (pid \(sender)) started: quitting this one")
            NSApp.terminate(nil)
        }
    }

    @objc private func olderInstanceBusy(_ note: Notification) {
        Log.info("An older copy is busy: this one quits")
        NSApp.terminate(nil)
    }

    /// "Esci" closes the encrypted volume first (same rules as "Espelli disco"): left open,
    /// it kept the disk busy after the app had quit (user report 2026-10-11). Not while a
    /// backup runs, and not when a newer copy takes over (that one keeps using the volume).
    /// After a refusal, a second "Esci" quits anyway: the refusal is on screen.
    private func quitClosingStore() {
        if case .failed = uiState.ejection?.phase { NSApp.terminate(nil); return }
        guard let config, let setup = config.encryption.setup,
              EncryptedStore.isOpen(setup) || EncryptedStore.attachedImageDevice(setup) != nil,
              !DiskEjection.backupLockIsLive(setup) else { NSApp.terminate(nil); return }
        let disk = config.diskURL
        uiState.ejection = EjectionFeedback(disk: disk, phase: .closingStore)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = DiskEjection.run(disk: disk, store: setup, processesUsing: Self.processesUsing,
                                           storeOnly: true) { _ in }
            DispatchQueue.main.async {
                if outcome == .succeeded { NSApp.terminate(nil); return }
                self.uiState.ejection?.phase = outcome
            }
        }
    }

    // MARK: - Encrypted backups (4.1)

    /// Moves backups into an encrypted store on the same disk. Old snapshots stay where they are.
    private func showEncryptionSetup() {
        guard !uiState.isEjecting else { return }
        guard let config = freshConfig(), config.encryption.setup == nil else { return }
        guard FileManager.default.fileExists(atPath: config.diskURL.path) else {
            sendNotification(title: "Disco di backup non collegato", body: "Collegalo per cifrare i backup.")
            return
        }
        popover.performClose(nil)
        // Still creating the store with its window closed: show that one, never a second creation.
        if encryptionModel?.creating == true, let wc = encryptionWC {
            wc.showWindow(nil)
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = EncryptionSetupModel(disk: config.diskURL, baseConfig: { [weak self] in self?.freshConfig() })
        encryptionModel = model
        model.onDone = { [weak self] newConfig in
            guard let self else { return }
            do {
                try newConfig.save(to: Config.defaultPath)
                self.config = try Config.load(from: Config.defaultPath)
            } catch {
                self.sendNotification(title: "Configurazione non salvata", body: error.localizedDescription)
                return
            }
            self.encryptionWC?.window?.close()
            self.encryptionWC = nil
            Log.info("Backups now encrypted: \(newConfig.encryption.container)")
            self.sendNotification(title: "Backup cifrati attivi", body: "Il primo backup cifrato parte ora.")
            self.pollStatus(forceProtection: true)
            self.handleRequestBackup()
        }
        let wc = EncryptionSetupWindowController(model: model)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        encryptionWC = wc
    }

    // MARK: - First launch

    private func showOnboarding() {
        guard !uiState.isEjecting else { return }
        popover.performClose(nil)
        if let wc = onboardingWC, wc.window?.isVisible == true {
            wc.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let model = OnboardingModel()
        model.onFinish = { [weak self] newConfig, schedule in self?.finishOnboarding(newConfig, schedule: schedule) }
        model.onAdopted = { [weak self] adopted in
            guard let self, !FileManager.default.fileExists(atPath: Config.defaultPath.path) else { return }
            try? FileManager.default.createDirectory(atPath: AppIdentity.configDir, withIntermediateDirectories: true)
            try? adopted.save(to: Config.defaultPath)
            self.config = try? Config.load(from: Config.defaultPath)
            Log.info("New Mac: backups continue into \(adopted.encryption.container)")
        }
        model.onRestoreNewMac = { [weak self] backupDir in
            self?.onboardingWC?.window?.close()
            self?.openRestoreCenter(destination: backupDir, tab: .newMac)
        }
        let wc = OnboardingWindowController(model: model)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWC = wc
    }

    private func finishOnboarding(_ newConfig: Config, schedule: Int??) {
        do {
            try FileManager.default.createDirectory(atPath: AppIdentity.configDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: Config.defaultPath.path) {
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
                try FileManager.default.copyItem(atPath: Config.defaultPath.path, toPath: Config.defaultPath.path + ".bak-" + stamp)
            }
            try newConfig.save(to: Config.defaultPath)
            config = try Config.load(from: Config.defaultPath)
        } catch {
            sendNotification(title: "Configurazione non salvata", body: error.localizedDescription)
            return
        }
        if let schedule { handleSetSchedule(schedule) }
        onboardingWC?.window?.close()
        onboardingWC = nil
        Log.info("Onboarding done: \(newConfig.source.paths.count) paths, \(newConfig.databases.postgres.count) databases")
        sendNotification(title: "Primo backup avviato",
                         body: "\(newConfig.source.paths.count) cartelle e \(newConfig.databases.postgres.count) database su \(newConfig.diskURL.lastPathComponent).")
        pollStatus()
        handleRequestBackup()
    }

    /// Refreshes launchd's app identity after updates, including existing calendar jobs.
    /// Busy or disconnected destinations are retried without stopping a scheduled process.
    private lazy var scheduleRefresher = ScheduleRegistrationRefresher(
        isBusy: { [weak self] in self?.isBusyForUpdate ?? true },
        refresh: { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: ScheduleManager.plistPath.path),
                  let current = self.freshConfig() else { return .notNeeded }
            return try ScheduleManager.refreshScheduleRegistrationWhenIdle(
                destination: URL(fileURLWithPath: current.destination.path)) ? .refreshed : .deferred
        },
        scheduleRetry: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        },
        updateScheduleLabel: { [weak self] in self?.refreshScheduleLabel() },
        reportFailure: { [weak self] readable, error in
            Log.error("Schedule registration refresh failed: \(error.localizedDescription)")
            self?.sendNotification(title: "Pianificazione non aggiornata", body: readable)
        },
        onFinished: { [weak self] in self?.migrateLegacyScheduleAgent() })

    private func refreshSchedulesWhenIdle() {
        scheduleRefresher.run()
        websiteScheduleRefresher.run()
    }

    /// The same for the copies of the websites, whose job never waits for the backup disk.
    private lazy var websiteScheduleRefresher = ScheduleRegistrationRefresher(
        isBusy: { [weak self] in self?.uiState.isUpdating ?? true },
        refresh: {
            guard let config = try? Config.load(from: Config.defaultPath) else { return .notNeeded }
            return try WebsiteAgent(home: AppIdentity.home).refreshRegistration(for: config.websiteSites().sites)
        },
        scheduleRetry: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        },
        updateScheduleLabel: { [weak self] in self?.websites.refresh(askingLaunchd: true) },
        reportFailure: { [weak self] readable, error in
            Log.error("Website schedule registration refresh failed: \(error.localizedDescription)")
            self?.sendNotification(title: "Copia automatica dei siti non aggiornata", body: readable)
        },
        onFinished: {}, failureMessage: WebsiteAgent.refreshFailureMessage)

    private func migrateLegacyScheduleAgent() {
        let legacy = AppIdentity.home + "/Library/LaunchAgents/\(AppIdentity.legacyLaunchAgentLabel).plist"
        guard FileManager.default.fileExists(atPath: legacy) else { return }
        if let done = ScheduleManager.migrateLegacyAgent() {
            Log.info("Legacy schedule migrated: \(done)")
            refreshScheduleLabel()
        }
    }

    // MARK: - Popover

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            pollStatus()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            watchForOutsideClick()
        }
    }

    /// `.transient` dismisses the popover on a click the app itself receives, but this is an
    /// `LSUIElement` agent that never becomes active, so a click in *another* app is never
    /// delivered and the popover just stays there — floating over whatever the user moved on
    /// to. A global monitor sees exactly the events `.transient` cannot: those belonging to
    /// other applications. Clicks inside our own popover stay with `.transient`, which is why
    /// this is a global and not a local monitor.
    private func watchForOutsideClick() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
        }
    }

    /// Paired with `watchForOutsideClick`. Hooked to `popoverDidClose` rather than to each
    /// call site because the popover is closed from a dozen action handlers, and a monitor
    /// left installed keeps observing every click on the machine for nothing.
    private func stopWatchingForOutsideClick() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    private func updateVisibleProgressPolling() {
        guard popover.isShown, uiState.canRefreshBackupProgress else {
            visibleProgressTimer?.invalidate()
            visibleProgressTimer = nil
            return
        }
        guard visibleProgressTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshVisibleBackupProgress() }
        }
        timer.tolerance = 0.2
        visibleProgressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshVisibleBackupProgress() {
        guard popover.isShown, uiState.canRefreshBackupProgress else {
            updateVisibleProgressPolling()
            return
        }
        guard let status = StatusWriter().read() else { return }
        guard status.state == "running" else {
            pollStatus()
            return
        }
        uiState.status = status
    }

    // MARK: - Action handlers

    private func handleRequestCleanupMenu() {
        guard !uiState.isEjecting else { return }
        let menu = NSMenu()
        let header = NSMenuItem(title: "Elimina backup più vecchi di:", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for age in CleanupAge.allCases {
            let item = NSMenuItem(title: "\(age.label)…", action: #selector(cleanupMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = age.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let limit = config?.retention.maxGB ?? 0
        let limitItem = NSMenuItem(title: limit > 0 ? "Limite di spazio: \(limit) GB…" : "Limite di spazio…",
                                   action: #selector(spaceLimitMenuAction), keyEquivalent: "")
        limitItem.target = self
        menu.addItem(limitItem)
        if let button = statusItem.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.frame.height + 4), in: button)
        }
    }

    @objc private func spaceLimitMenuAction() { showSpaceLimit() }

    // MARK: - Space limit (4.6)

    private func showSpaceLimit() {
        guard let config = freshConfig() else { return }
        popover.performClose(nil)
        if let wc = spaceLimitWC, wc.window?.isVisible == true {
            wc.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let model = SpaceLimitModel(config: config)
        model.onSave = { [weak self] gb, days in
            guard let self, var fresh = self.freshConfig() else { return }
            fresh.retention.maxGB = gb
            fresh.retention.minDays = days
            do {
                try fresh.save(to: Config.defaultPath)
                self.config = try Config.load(from: Config.defaultPath)
            } catch {
                self.sendNotification(title: "Limite non salvato", body: error.localizedDescription)
                return
            }
            Log.info("Space limit: \(gb == 0 ? "off" : "\(gb) GB"), at least \(days) days kept")
            self.spaceLimitWC?.window?.close()
            self.spaceLimitWarned = nil
            self.enforceSpaceLimit()
        }
        let wc = SpaceLimitWindowController(model: model)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        spaceLimitWC = wc
    }

    /// After a backup (and at launch): over the limit, the oldest snapshots go through the
    /// cleanup job, which stops as soon as the backups are back under it.
    private func enforceSpaceLimit() {
        guard let config, config.retention.maxGB > 0, SpaceBudget.appliesTo(config), !spaceLimitChecking, !uiState.isRunning,
              CleanupJob.load() == nil, BackupEngine.isVolumeReallyMounted(config.destination.path) else { return }
        spaceLimitChecking = true
        DispatchQueue.global(qos: .utility).async { [weak self, config] in
            let destination = URL(fileURLWithPath: config.destination.path)
            let usage = SpaceBudget.usage(at: destination, disk: config.diskURL)
            let plan = SpaceBudget.overLimitPlan(config: config)
            DispatchQueue.main.async { [weak self, usage, plan] in
                guard let self else { return }
                self.spaceLimitChecking = false
                let limit = UInt64(config.retention.maxGB) * SpaceBudget.gigabyte
                guard let usage, usage.used > limit else { return }
                if let plan, CleanupJob.load() == nil {
                    CleanupJob.add(plan)
                    Log.info("Space limit exceeded (\(Fmt.formatBytes(usage.used)) of \(Fmt.formatBytes(limit))): removing the oldest snapshots")
                    self.sendNotification(title: "Limite di spazio superato",
                                          body: "I backup usano \(Fmt.formatBytes(usage.used)) su \(Fmt.formatBytes(limit)): elimino i più vecchi in sottofondo.")
                    self.resumeCleanupIfNeeded()
                } else if plan == nil, self.spaceLimitWarned.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true {
                    self.spaceLimitWarned = Date()
                    Log.warn("Space limit exceeded but nothing may be removed (minimum days and the 3 newest complete)")
                    self.sendNotification(title: "Limite di spazio troppo piccolo",
                                          body: "I backup usano \(Fmt.formatBytes(usage.used)) e il limite è \(Fmt.formatBytes(limit)), ma quelli più vecchi sono già protetti. Alza il limite o riduci i giorni sempre conservati.")
                }
            }
        }
    }

    @objc private func cleanupMenuAction(_ sender: NSMenuItem) {
        guard let age = CleanupAge(rawValue: sender.tag) else { return }
        handleRequestCleanup(age)
    }

    private func handleRequestCleanup(_ age: CleanupAge) {
        guard let config, !uiState.isRunning, !uiState.isCleaning, !uiState.isEjecting, !isReplacingApp else { return }
        let destination = URL(fileURLWithPath: config.destination.path)
        uiState.cleanupPhase = .reading
        popover.performClose(nil)

        DispatchQueue.global(qos: .utility).async {
            do {
                let cleanup = try SnapshotCleanup(at: destination, age: age)
                DispatchQueue.main.async {
                    guard !cleanup.candidates.isEmpty else {
                        self.finishCleanup(message: "Nessun backup più vecchio di \(age.label) da eliminare.")
                        return
                    }
                    self.uiState.cleanupPhase = .awaitingConfirmation
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Eliminare \(cleanup.candidates.count) vecchi backup?"
                    let examples = cleanup.candidates.prefix(5).map(\.name).joined(separator: "\n")
                    let more = cleanup.candidates.count > 5 ? "\n… e altri \(cleanup.candidates.count - 5)" : ""
                    alert.informativeText = """
                    Disco: \(destination.path)
                    Spazio libero ora: \(BackupEngine.formatBytes(cleanup.freeBytes))
                    Più vecchi di \(age.label), prima del \(cleanup.cutoff.formatted(date: .abbreviated, time: .shortened)).

                    \(examples)\(more)

                    L'ultimo backup viene sempre conservato. I file originali non vengono toccati.
                    L'eliminazione è definitiva. I file condivisi con altri backup liberano spazio solo quando non servono più a nessuno.
                    Va avanti da sola: puoi metterla in pausa, staccare il disco o spegnere il Mac e riprende dopo.
                    """
                    alert.addButton(withTitle: "Annulla")
                    alert.addButton(withTitle: "Elimina backup")
                    alert.buttons[1].hasDestructiveAction = true
                    NSApp.activate(ignoringOtherApps: true)
                    guard alert.runModal() == .alertSecondButtonReturn else {
                        self.uiState.cleanupPhase = nil
                        return
                    }
                    // A long job from here on (4.5): paused, resumed, and shown in the menu.
                    let names = cleanup.handOver()
                    let job = CleanupJob.add(CleanupJob.plan(destination: destination, cutoff: cleanup.cutoff, names: names))
                    self.uiState.cleanupPhase = nil
                    self.uiState.cleanupJob = job
                    Log.info("Cleanup planned: \(job.pending.count) snapshots older than \(age.label)")
                    self.resumeCleanupIfNeeded()
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishCleanup(message: error.localizedDescription, failed: true)
                }
            }
        }
    }

    // MARK: - Cleanup job (4.5)

    final class CleanupFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var cancelled: Bool { lock.withLock { value } }
        func set(_ v: Bool) { lock.withLock { value = v } }
    }
    private let cleanupFlag = CleanupFlag()
    private var cleanupRunning = false
    private var cleanupFailures = 0
    private var cleanupRetryAfter = Date.distantPast

    /// Starts or resumes the saved cleanup when nothing stands in its way; otherwise says why
    /// it waits. Called at every status poll, so it goes on by itself.
    private func resumeCleanupIfNeeded() {
        guard let job = CleanupJob.load() else {
            uiState.cleanupJob = nil
            return
        }
        uiState.cleanupJob = uiState.cleanupJobRunning ? uiState.cleanupJob ?? job : job
        guard !cleanupRunning else {
            // Steps aside for a backup, an ejection, an update or a move of the backups.
            if uiState.isRunning || uiState.isEjecting || isReplacingApp || DestinationMove.isMoving { cleanupFlag.set(true) }
            return
        }
        refreshCleanupFreed(job)
        let waiting: String?
        if job.pausedByUser { waiting = nil }
        else if config?.destination.path != job.destination { waiting = "riprende quando torna il disco di questi backup" }
        else if !BackupEngine.isVolumeReallyMounted(job.destination) { waiting = "riprende quando colleghi il disco" }
        else if uiState.isRunning { waiting = "riprende dopo il backup" }
        else if uiState.isEjecting || isReplacingApp || DestinationMove.isMoving || uiState.isCleaning { waiting = "riprende tra poco" }
        else if Date() < cleanupRetryAfter { waiting = "riprovo tra qualche minuto" }
        else { waiting = nil }
        uiState.cleanupJobWaiting = waiting
        guard !job.pausedByUser, waiting == nil else { return }
        cleanupRunning = true
        uiState.cleanupJobRunning = true
        cleanupFlag.set(false)
        let flag = cleanupFlag
        DispatchQueue.global(qos: .utility).async { [weak self, job] in
            var outcome: Result<CleanupJob.State, Error>
            do {
                outcome = .success(try CleanupJob.run(job, isCancelled: { flag.cancelled }, progress: { state in
                    DispatchQueue.main.async { [weak self, state] in
                        self?.uiState.cleanupJob = state
                        self?.refreshCleanupFreed(state)
                    }
                }))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self, outcome] in
                guard let self else { return }
                self.cleanupRunning = false
                self.uiState.cleanupJobRunning = false
                switch outcome {
                case .success(let final):
                    self.cleanupFailures = 0
                    // A plan added at the last moment keeps the job alive: the next poll goes on.
                    guard CleanupJob.finish() else { self.uiState.cleanupJob = CleanupJob.load(); return }
                    self.uiState.cleanupJob = nil
                    let freed = Fmt.formatBytes(self.cleanupFreedBytes(final))
                    Log.info("Cleanup finished: \(final.done.count) snapshots removed, \(freed) freed")
                    self.sendNotification(title: "Pulizia finita",
                                          body: "Eliminati \(final.done.count) vecchi backup, liberati \(freed). Ultimi backup conservati.")
                    self.pollStatus(forceProtection: true)
                case .failure(let error as CleanupJob.Stop):
                    self.uiState.cleanupJob = CleanupJob.load()
                    Log.info("Cleanup paused: \(error)")
                case .failure(let error):
                    // A real failure: keep the plan and try again later, without a notification storm.
                    self.cleanupFailures += 1
                    self.cleanupRetryAfter = Date().addingTimeInterval(600)
                    self.uiState.cleanupJob = CleanupJob.load()
                    Log.error("Cleanup failed: \(error.localizedDescription)")
                    if self.cleanupFailures == 1 {
                        self.sendNotification(title: "Pulizia interrotta", body: error.localizedDescription + " Riprovo tra 10 minuti.")
                    }
                }
            }
        }
    }

    private func cleanupFreedBytes(_ job: CleanupJob.State) -> UInt64 {
        let now = BackupEngine.diskFreeSpace(at: job.destination)
        return now > job.freeAtStart ? now - job.freeAtStart : 0
    }

    private func refreshCleanupFreed(_ job: CleanupJob.State) {
        guard BackupEngine.isVolumeReallyMounted(job.destination) else { return }
        uiState.cleanupFreedBytes = cleanupFreedBytes(job)
    }

    private func pauseCleanup() {
        guard let job = CleanupJob.update({ $0.pausedByUser = true }) else { return }
        cleanupFlag.set(true)
        uiState.cleanupJob = job
        Log.info("Cleanup paused by the user")
    }

    private func resumeCleanupByHand() {
        guard let job = CleanupJob.update({ $0.pausedByUser = false }) else { return }
        cleanupRetryAfter = .distantPast
        uiState.cleanupJob = job
        Log.info("Cleanup resumed by the user")
        resumeCleanupIfNeeded()
    }

    /// The snapshot being removed is no longer a backup: it is finished; the others stay.
    private func stopCleanupRest() {
        guard let job = CleanupJob.update({ $0.pending = []; $0.pausedByUser = false }) else { return }
        Log.info("Cleanup: the remaining snapshots are kept")
        if job.current == nil && !cleanupRunning, CleanupJob.finish() {
            uiState.cleanupJob = nil
            return
        }
        uiState.cleanupJob = job
        resumeCleanupIfNeeded()
    }

    /// Runs `action` once the cleanup has stopped touching the disk (at most a few seconds).
    private func afterCleanupStops(_ action: @escaping () -> Void) {
        guard cleanupRunning else { action(); return }
        cleanupFlag.set(true)
        var waited = 0.0
        func check() {
            if !cleanupRunning || waited > 30 { action(); return }
            waited += 0.5
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check() }
        }
        check()
    }

    private func finishCleanup(message: String, failed: Bool = false) {
        uiState.cleanupPhase = nil
        if failed { Log.error("Cleanup failed: \(message)") }
        pollStatus()
        let alert = NSAlert()
        alert.alertStyle = failed ? .warning : .informational
        alert.messageText = failed ? "Pulizia non completata" : "Pulizia backup"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// "Esegui ora": back up what is configured, now. Choosing folders is a separate action
    /// (the picker used to stand in front of every backup and rewrite the source list).
    private func handleRequestBackup() {
        guard !uiState.isCleaning, !uiState.isEjecting else { return }
        popover.performClose(nil)
        startBackup()
    }

    private func handleChooseSources() {
        guard !uiState.isCleaning, !uiState.isEjecting else { return }
        guard let config = freshConfig() else { return }
        popover.performClose(nil)

        let treeWC = TreeWindowController(
            mode: .backup,
            enabledPaths: Set(config.source.paths),
            includeRightsManagedFiles: config.protection.includeRightsManagedFiles,
            onConfirmBackup: { [weak self] selectedPaths, includeRightsManagedFiles in
                self?.treeWindowController = nil
                self?.startBackup(selectedPaths: selectedPaths, includeRightsManagedFiles: includeRightsManagedFiles)
            }
        )
        treeWC.showWindow(nil)
        treeWC.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        treeWindowController = treeWC
    }

    private func handleRequestRestore() {
        guard requireBackupAccess(restoring: true), let config else { return }
        let snapshots = SnapshotCatalog.list(at: URL(fileURLWithPath: config.destination.path))
        guard !snapshots.isEmpty else { return }
        popover.performClose(nil)

        let entries = snapshots.map { SnapshotEntry(url: $0.url) }

        if entries.count == 1 {
            openRestoreTree(snapshotURL: entries[0].url)
            return
        }

        // Multiple snapshots — show picker first
        let picker = SnapshotPickerWindowController(
            entries: entries,
            onPick: { [weak self] url in
                self?.snapshotPickerWC = nil
                self?.openRestoreTree(snapshotURL: url)
            },
            onCancel: { [weak self] in self?.snapshotPickerWC = nil }
        )
        picker.showWindow(nil)
        picker.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        snapshotPickerWC = picker
    }

    private func openRestoreTree(snapshotURL: URL) {
        let treeWC = TreeWindowController(
            mode: .restore(snapshotURL: snapshotURL),
            onConfirmRestore: { [weak self] url, items, brewInstall, overrides in
                self?.treeWindowController = nil
                self?.startRestore(snapshotURL: url, items: items, brewInstall: brewInstall, overrides: overrides)
            }
        )
        treeWC.showWindow(nil)
        treeWC.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        treeWindowController = treeWC
    }

    /// The config as it is on disk now. The copy loaded at launch can be stale (the file may
    /// have been edited since): saving it would silently undo those edits (seen 2026-10-07).
    private func freshConfig() -> Config? {
        (try? Config.load(from: Config.defaultPath)) ?? config
    }

    private func startBackup(selectedPaths: [String]? = nil, includeRightsManagedFiles: Bool? = nil) {
        guard !uiState.isCleaning, !uiState.isEjecting, !isReplacingApp else { return }
        if cleanupRunning {
            afterCleanupStops { [weak self] in self?.startBackup(selectedPaths: selectedPaths, includeRightsManagedFiles: includeRightsManagedFiles) }
            return
        }
        uiState.dismissEjection()
        let pending: Config
        do {
            pending = try Config.forBackup(selectedPaths: selectedPaths,
                                           includeRightsManagedFiles: includeRightsManagedFiles)
        } catch {
            Log.error("Cannot save backup preferences: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Impossibile leggere o salvare le impostazioni"
            alert.informativeText = "Backup non avviato. \(error.localizedDescription)"
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
        self.config = pending
        iconManager.setState(.running)
        uiState.appState = .running
        Log.info("Backup started: \(pending.source.paths.count) paths -> \(pending.destination.path)")

        Task.detached(priority: BackupEngine.WORK_PRIORITY) {
            do {
                let result = try await AutomaticCoverage.prepareAndRun(
                    selectedPaths: selectedPaths, includeRightsManagedFiles: includeRightsManagedFiles,
                    onPrepared: { config in
                        await MainActor.run {
                            self.config = config
                            self.uiState.config = config
                        }
                    })
                await MainActor.run {
                    if let m = result?.manifest {
                        if m.complete {
                            Log.info("Backup completed: complete")
                            self.sendNotification(title: "Backup completo",
                                                  body: "\(m.filesProcessed) file salvati, 0 errori.")
                        } else {
                            Log.warn("Backup completed: INCOMPLETE")
                            self.sendNotification(title: "Backup incompleto",
                                                  body: m.incompleteReasons.first ?? "Apri il menu per i dettagli.")
                        }
                    }
                    self.pollStatus(forceProtection: true)
                }
            } catch BackupError.lockExists {
                // Another backup (the nightly one, or a second click) is already running:
                // that is not a failure, show the running one (seen 2026-10-07).
                await MainActor.run {
                    Log.info("Backup request ignored: another backup is already running")
                    self.sendNotification(title: "C'è già un backup in corso",
                                          body: "Ti avviso quando finisce.")
                    self.pollStatus()
                }
            } catch {
                await MainActor.run {
                    Log.error("Backup failed: \(error.localizedDescription)")
                    self.iconManager.setState(.error)
                    self.uiState.appState = .error
                    self.sendNotification(title: "Backup non riuscito",
                                          body: error.localizedDescription)
                }
            }
        }
    }

    private func handleStop() {
        // F-14: .stopping shows "Stopping…" in UI until engine drain confirms idle
        uiState.appState = .stopping
        iconManager.setState(.stopping)
        BackupEngine.stop()
        // A scheduled backup runs in its own process: ask it to stop too (it finishes the
        // snapshot as incomplete). Before 4.1.2 the menu waited for it forever.
        if let config, let content = try? String(contentsOfFile: config.destination.path + "/rustymacbackup.lock", encoding: .utf8),
           let pid = Int32(content.split(separator: "\n").first.map(String.init) ?? ""),
           pid != ProcessInfo.processInfo.processIdentifier, kill(pid, 0) == 0 {
            Log.info("Stopping the scheduled backup (pid \(pid))")
            kill(pid, SIGTERM)
        }
        pollStatus()
    }

    /// A running cleanup stops first (it resumes when the disk comes back).
    private func handleEject() {
        guard !uiState.isEjecting else { return }
        afterCleanupStops { [weak self] in self?.ejectNow() }
    }

    private func ejectNow() {
        guard !uiState.isEjecting else { return }
        guard let config = config else { return }
        let volumePath = config.diskURL
        let volumeName = volumePath.lastPathComponent
        func blocked(_ reason: String) {
            uiState.ejection = EjectionFeedback(disk: volumePath, phase: .failed(reason))
            sendNotification(title: "Disco non espulso", body: reason)
        }
        guard !uiState.isCleaning, !uiState.isRunning, !uiState.isUpdating else {
            blocked("C'è un'operazione in corso. Aspetta che finisca e riprova.")
            return
        }
        guard !storeOpening, !compactingStore else {
            blocked("Il backup cifrato si sta aprendo o recuperando spazio. Aspetta che finisca e riprova.")
            return
        }
        guard !recoveryCopying else {
            blocked("Sto aggiornando l'app di ripristino sul disco. Aspetta che finisca e riprova.")
            return
        }
        guard restoreCenterWC?.window?.isVisible != true,
              encryptionWC?.window?.isVisible != true,
              onboardingWC?.window?.isVisible != true else {
            blocked("Chiudi prima la finestra di ripristino o configurazione, poi riprova.")
            return
        }
        // Never pull the disk from under a backup, also one the schedule started on its own.
        let lockPath = config.destination.path + "/rustymacbackup.lock"
        if BackupLockFile.holderIsLive(atPath: lockPath) {
            blocked("C'è un backup in corso su \(volumeName). Interrompilo o aspetta che finisca.")
            return
        }
        Log.info("Ejecting: \(volumePath.path)")

        let store = config.encryption.setup
        uiState.ejection = EjectionFeedback(disk: volumePath, phase: store == nil ? .ejecting : .closingStore)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = DiskEjection.run(disk: volumePath, store: store,
                                          processesUsing: Self.processesUsing,
                                          network: config.encryption.networkShare != nil) { phase in
                DispatchQueue.main.async { self.uiState.ejection?.phase = phase }
            }
            DispatchQueue.main.async {
                self.uiState.ejection = EjectionFeedback(disk: volumePath, phase: outcome)
                if outcome == .succeeded, config.encryption.networkShare != nil {
                    NAS.clearMountedByApp()
                    Log.info("NAS disconnected: \(volumeName)")
                    self.uiState.ejection = nil
                    self.pollStatus()
                } else if outcome == .succeeded {
                    Log.info("Disk ejected: \(volumeName)")
                    self.sendNotification(title: "Disco espulso", body: "\(volumeName) si può scollegare.")
                    self.iconManager.setState(.diskAbsent)
                    self.pollStatus()
                } else if case .failed(let reason) = outcome {
                    Log.error("Eject failed: \(volumeName) (\(reason))")
                    self.sendNotification(title: "Disco non espulso", body: reason)
                    self.pollStatus()
                }
            }
        }
    }

    /// Names of the processes with files open on a volume (lsof), comma separated.
    nonisolated private static func processesUsing(_ path: String) -> String {
        let r = Shell.run("/usr/sbin/lsof", ["-Fc", "+f", "--", path], timeout: 15)
        let names = r.stdout.split(separator: "\n").filter { $0.hasPrefix("c") }.map { String($0.dropFirst()) }
        return Array(Set(names)).sorted().joined(separator: ", ")
    }

    /// On a NAS the backups are disconnected between backups: connect the shared folder and
    /// open the encrypted store first (off the main thread), then do `action`.
    private func withBackupConnected(_ action: @escaping () -> Void) {
        guard let config, config.encryption.networkShare != nil else { action(); return }
        lastNASUse = Date()
        if refreshBackupAccess() { action(); return }
        guard !nasConnecting, !uiState.isRunning else { return }
        nasConnecting = true
        uiState.storeOpening = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, config] in
            let failure: String?
            do { try EncryptedStore.ensureOpen(config); failure = nil }
            catch { failure = error.localizedDescription }
            DispatchQueue.main.async { [weak self, failure] in
                guard let self else { return }
                self.nasConnecting = false
                self.uiState.storeOpening = false
                self.lastNASUse = Date()
                self.pollStatus(forceProtection: true)
                if let failure { self.sendNotification(title: "NAS non collegato", body: failure); return }
                action()
            }
        }
    }

    /// A NAS the app connected for a restore is closed and disconnected once nothing uses it:
    /// a store left open on a share that disappears (the Mac leaves home) can be damaged.
    private func releaseIdleNAS() {
        guard let config, let share = config.encryption.networkShare, NAS.mountedByApp(share, expected: NAS.expectedFolder(config)),
              !nasConnecting, !isDiskBusy, Date().timeIntervalSince(lastNASUse) > 600,
              restoreCenterWC?.window?.isVisible != true, destinationWC?.window?.isVisible != true else { return }
        lastNASUse = Date()
        DispatchQueue.global(qos: .utility).async { [weak self, config] in
            NAS.release(config)
            DispatchQueue.main.async { [weak self] in self?.pollStatus() }
        }
    }

    // MARK: - Backup disk or NAS (4.4)

    private func showDestination() {
        popover.performClose(nil)
        if let wc = destinationWC, wc.window?.isVisible == true || destinationModel?.busy == true {
            wc.showWindow(nil)
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard uiState.canChangeDestination, !DestinationMove.isMoving else { return }
        let model = DestinationModel(currentConfig: { [weak self] in self?.freshConfig() })
        model.onDone = { [weak self] newConfig in
            guard let self else { return }
            do {
                try newConfig.save(to: Config.defaultPath)
                self.config = try Config.load(from: Config.defaultPath)
            } catch {
                self.sendNotification(title: "Configurazione non salvata", body: error.localizedDescription)
                return
            }
            let place = newConfig.encryption.networkShare?.label ?? newConfig.diskURL.lastPathComponent
            self.sendNotification(title: "Backup spostati", body: "Da ora i backup vanno su \(place). Parte subito un backup.")
            self.lastRecoveryCompletion = ""
            self.recoveryRetryAfter = .distantPast
            self.refreshRecoveryAppOnDisk()
            self.pollStatus(forceProtection: true)
            self.handleRequestBackup()
        }
        destinationModel = model
        let wc = DestinationWindowController(model: model)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        destinationWC = wc
    }

    // MARK: - Websites

    private func showWebsites() {
        popover.performClose(nil)
        if websitesWC == nil { websitesWC = WebsitesWindowController(model: websites) }
        websitesWC?.present()
    }

    private func handleOpenFolder() {
        guard requireBackupAccess(restoring: false), let config else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: config.destination.path)) {
            sendNotification(title: "Backup non aperto", body: "Finder non riesce ad aprire la cartella di backup.")
        }
    }

    @discardableResult
    private func refreshBackupAccess() -> Bool {
        guard let config else {
            uiState.cachedBackupAccessible = false
            return false
        }
        guard BackupEngine.isVolumeReallyMounted(config.diskURL.path),
              BackupEngine.isVolumeReallyMounted(config.destination.path) else {
            uiState.cachedBackupAccessible = false
            uiState.cachedHasBackups = false
            return false
        }
        let answer = storeProbe.answer(config.destination.path)
        storeAnswering = answer != .busy
        // The volume is there but not answering (macOS is checking it): keep what we knew.
        if answer == .busy { return uiState.cachedBackupAccessible }
        let accessible = answer == .present
        uiState.cachedBackupAccessible = accessible
        if !accessible { uiState.cachedHasBackups = false }
        return accessible
    }

    private func requireBackupAccess(restoring: Bool) -> Bool {
        if refreshBackupAccess(), restoring, let config {
            uiState.cachedHasBackups = !SnapshotCatalog.list(at: URL(fileURLWithPath: config.destination.path)).isEmpty
        }
        guard restoring ? uiState.canRestore : uiState.canOpenBackupFolder else {
            sendNotification(title: "Backup non disponibile",
                             body: "Collega il disco e attendi l'apertura del backup cifrato. Riprova quando non ci sono operazioni in corso.")
            pollStatus()
            return false
        }
        return true
    }

    private func handleSelectDisk(_ volumeURL: URL) {
        guard !uiState.isEjecting else { return }
        uiState.dismissEjection()
        let backupDir = AppIdentity.backupFolder(on: volumeURL)
        do {
            try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        } catch {
            sendNotification(title: "Errore", body: "Non riesco a creare la cartella di backup: \(error.localizedDescription)")
            return
        }

        let newConfig = generateDefaultConfig(backupPath: backupDir.path)
        do {
            try newConfig.save(to: Config.defaultPath)
            config = try Config.load(from: Config.defaultPath)
        } catch {
            sendNotification(title: "Errore", body: "Non riesco a salvare la configurazione: \(error.localizedDescription)")
            return
        }

        sendNotification(title: "Setup complete",
                         body: "Backing up \(newConfig.source.paths.count) paths to \(volumeURL.lastPathComponent)")
        pollStatus()
    }

    private func startRestore(snapshotURL: URL, items: [String], brewInstall: Bool, overrides: [String: String] = [:]) {
        guard !uiState.isCleaning, !uiState.isEjecting, !isReplacingApp else { return }
        uiState.dismissEjection()
        // F-10: Preflight free-space check (payload × 2 to account for pre-restore backup copy)
        let estimate = RestoreEngine.estimateRestoreSize(snapshotURL: snapshotURL, items: items)
        let required = estimate * 2
        let available = BackupEngine.diskFreeSpace(at: NSHomeDirectory())
        if required > available && required > 0 {
            let alert = NSAlert()
            alert.messageText = "Spazio insufficiente per il restore"
            alert.informativeText = "Servono circa \(Fmt.formatBytes(required)) liberi, disponibili \(Fmt.formatBytes(available))."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Annulla")
            alert.runModal()
            return
        }

        iconManager.setState(.running)
        uiState.appState = .restoring  // F-14: distinct state from backup .running
        restoresInFlight += 1
        Log.info("Restore started: \(items.count) items from \(snapshotURL.lastPathComponent)")
        sendNotification(title: "Ripristino avviato",
                         body: "Ripristino \(items.count) elementi da \(snapshotURL.lastPathComponent)…")

        // Reopen popover so user can see progress bar
        if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 1. Brew FIRST — installs missing tools before restoring their configs
            var brewOK = true
            if brewInstall {
                DispatchQueue.main.async { [weak self] in
                    self?.sendNotification(title: "Programmi Homebrew…",
                                           body: "Installazione in corso (qualche minuto)…")
                    if var s = self?.uiState.status {
                        s.currentFile = "Installing Homebrew packages…"
                        self?.uiState.status = s
                    }
                }
                brewOK = RestoreEngine.restoreHomebrew(snapshotURL: snapshotURL)
            }

            // 2. Restore files
            let result = RestoreEngine.restore(snapshotURL: snapshotURL, items: items,
                                               destinationOverrides: overrides) { item, done, total in
                Log.info("Restoring [\(done)/\(total)] \(item)")
                DispatchQueue.main.async { [weak self] in
                    guard var s = self?.uiState.status else { return }
                    s.state = "running"
                    s.currentFile = item
                    s.filesDone = UInt64(done)
                    s.filesTotal = UInt64(total)
                    s.bytesCopied = 0
                    self?.uiState.status = s
                }
            }

            DispatchQueue.main.async { [weak self, brewOK] in
                self?.restoresInFlight -= 1
                self?.iconManager.setState(.idle)
                let brewMsg = brewInstall ? (brewOK ? "\nProgrammi Homebrew installati." : "\nHomebrew con errori.") : ""
                let backupMsg = result.backedUpTo.isEmpty ? "" : "\nLe versioni precedenti sono annullabili dal menu."
                Log.info("Restore complete: \(result.restored) restored, \(result.overwritten) overwritten, \(result.failed) failed")
                self?.sendNotification(
                    title: "Ripristino completato",
                    body: "\(result.restored) ripristinati, \(result.overwritten) sostituiti, \(result.failed) non riusciti\(brewMsg)\(backupMsg)")

                // F-18: Show restore result card for 60s
                self?.uiState.restoreResult = RestoreResultSummary(
                    restored: result.restored, overwritten: result.overwritten,
                    failed: result.failed, backedUpTo: result.backedUpTo)
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                    self?.uiState.restoreResult = nil
                }

                // Only a Mac with no config gets one generated: never replace the user's own.
                if !FileManager.default.fileExists(atPath: Config.defaultPath.path) {
                    let backupDir = snapshotURL.deletingLastPathComponent()
                    try? generateDefaultConfig(backupPath: backupDir.path).save(to: Config.defaultPath)
                }
                self?.config = try? Config.load(from: Config.defaultPath)
                self?.pollStatus()
            }
        }
    }

    private func handleUndoRestore() {
        guard !uiState.isEjecting, !isReplacingApp else { return }
        uiState.dismissEjection()
        // 3.0 restores keep an exact record (undo.json): use it, it also removes files the
        // restore created. Older pre-restore folders keep the previous behaviour.
        if let undoDir = latestUndoDir() {
            popover.performClose(nil)
            restoresInFlight += 1
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let outcome = (try? SelectiveRestore.undoDetailed(undoDir)) ?? UndoOutcome(failed: 1)
                DispatchQueue.main.async { [weak self] in
                    self?.restoresInFlight -= 1
                    var body = "\(outcome.restored) file rimessi com'erano"
                    if !outcome.keptBecauseChanged.isEmpty {
                        body += ", \(outcome.keptBecauseChanged.count) lasciati perché modificati dopo il ripristino"
                    }
                    if outcome.failed > 0 { body += ", \(outcome.failed) non riusciti" }
                    self?.sendNotification(title: "Ripristino annullato", body: body + ".")
                    self?.pollStatus()
                }
            }
            return
        }
        guard let backupDir = RestoreEngine.latestPreRestoreBackup() else { return }
        popover.performClose(nil)
        iconManager.setState(.running)
        uiState.appState = .running
        sendNotification(title: "Annullo il ripristino…", body: "Rimetto i file originali")
        Log.info("Undo restore started from \(backupDir.lastPathComponent)")
        restoresInFlight += 1

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = RestoreEngine.undoRestore(from: backupDir)
            DispatchQueue.main.async { [weak self] in
                self?.restoresInFlight -= 1
                self?.iconManager.setState(.idle)
                Log.info("Undo complete: \(result.restored) restored, \(result.failed) failed")
                self?.sendNotification(
                    title: "Ripristino annullato",
                    body: "\(result.restored) file rimessi com'erano, \(result.failed) non riusciti")
                self?.pollStatus()
            }
        }
    }

    // MARK: - Auto-update

    /// Checks at launch (after 30 s) and then every hour tick; asks GitHub at most every
    /// `AutoUpdater.checkInterval`. A found update installs on its own when nothing is running;
    /// one put off by a backup installs as soon as it ends (`updateRetry`, at the status poll).
    private func startUpdateSchedule() {
        if let previous = AutoUpdater.consumeUpdatedFrom() {
            sendNotification(title: "\(AppIdentity.name) aggiornato",
                             body: "Dalla \(previous) alla \(AutoUpdater.currentVersion). Le novità sono nelle note di rilascio su GitHub.")
        }
        uiState.autoInstallUpdates = AutoUpdater.autoInstall
        guard AutoUpdater.isInstalledCopy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.updateTick(force: true) }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTick(force: false) }
        }
        updateTimer?.tolerance = 300
    }

    private func updateTick(force: Bool) {
        if let version = uiState.updateAvailable {
            if AutoUpdater.autoInstall && version != rejectedUpdate { installUpdate(version, userInitiated: false) }
            return
        }
        let due = force || (AutoUpdater.lastCheck.map { Date().timeIntervalSince($0) >= AutoUpdater.checkInterval } ?? true)
        guard due else { return }
        Task { [weak self] in
            let found = await AutoUpdater.checkForUpdate()
            DispatchQueue.main.async {
                guard let self, let found else { return }
                Log.info("Update available: \(found)")
                self.uiState.updateAvailable = found
                if AutoUpdater.autoInstall { self.installUpdate(found, userInitiated: false) }
            }
        }
    }

    /// The checked update is replacing the app and will quit it in seconds: start nothing new.
    private var isReplacingApp: Bool { AppReplacement.inProgress }

    /// Something is writing to the disk or the app: an update would interrupt it.
    private var isBusyForUpdate: Bool {
        uiState.isUpdating || isDiskBusy
    }

    /// A backup (from the menu or the schedule), restore, undo, cleanup, ejection, compaction,
    /// recovery copy or store opening is running, or a setup window may be copying. The app's
    /// own update is not counted here (`UpdateRetryGate`).
    private var isDiskBusy: Bool {
        var activity = DiskActivity()
        activity.polledBusy = [.running, .stopping, .restoring].contains(uiState.appState)
        activity.maintenance = uiState.isCleaning || uiState.isEjecting || recoveryCopying
            || compactingStore || storeOpening
        activity.restoresInFlight = restoresInFlight
        activity.restoreWindowBusy = restoreCenterModel?.isWriting == true
        activity.setupWindowOpen = encryptionWC?.window?.isVisible == true || onboardingWC?.window?.isVisible == true
            || encryptionModel?.creating == true  // creating the store goes on with its window closed
            || destinationModel?.busy == true || DestinationMove.isMoving
        if !activity.isBusy, let config {
            let lockPath = config.destination.path + "/rustymacbackup.lock"
            if FileManager.default.fileExists(atPath: lockPath) {
                activity.lockHolderAlive = BackupLockFile.holderIsLive(atPath: lockPath)
            }
        }
        return activity.isBusy
    }

    private func handleRequestUpdate() {
        guard let version = uiState.updateAvailable else { return }
        installUpdate(version, userInitiated: true)
    }

    private func installUpdate(_ version: String, userInitiated: Bool) {
        guard !uiState.isUpdating else { return }
        // "Aggiorna" pressed during a backup still counts as asked by hand when it ends.
        let byHand = userInitiated || updateRequestedByHand
        // A copy or an export of a website runs from this very bundle: replaced now, it could fail.
        if isBusyForUpdate || websites.holdsTheApp {
            // Automatic: `updateRetry` tries again as soon as the disk is quiet. Asked by hand: say why not now.
            updateRetry.deferred()
            if userInitiated {
                updateRequestedByHand = true
                sendNotification(title: "Aggiornamento rimandato",
                                 body: websites.holdsTheApp && !isDiskBusy
                                    ? "La copia o l'esportazione di un sito web è in corso: aggiorno appena finisce."
                                    : "C'è un'operazione sul disco in corso: aggiorno appena finisce.")
            }
            return
        }
        // Not ours to replace and nobody asked: keep the banner, never pop the Installer unasked.
        if !byHand && !AutoUpdater.canReplaceInPlace() { return }
        updateRequestedByHand = false
        uiState.isUpdating = true
        uiState.updatePhase = .downloading
        Task { [weak self] in
            do {
                try await AutoUpdater.install(version: version, onPhase: { [weak self] phase in
                    DispatchQueue.main.async { self?.uiState.updatePhase = phase }
                }, readyToSwap: { [weak self] in
                    // The download took a while: a backup or restore may have started meanwhile,
                    // also a scheduled one still opening the store before taking its lock.
                    // Something seen running arms `updateRetry` (it may end before any poll sees it);
                    // a failed launchd query does not, or the update would be fetched every 30 s.
                    let scheduled = await Task.detached { () -> Bool? in
                        do { return try ScheduleManager.scheduleJobIsRunning() } catch {
                            Log.warn("Update: cannot tell whether a scheduled backup runs: \(error.localizedDescription)")
                            return nil
                        }
                    }.value
                    guard let scheduled else { return false }
                    return await MainActor.run { [weak self] in
                        guard let self else { return false }
                        guard !scheduled, !self.isDiskBusy, !self.websites.holdsTheApp else {
                            self.updateRetry.deferred()
                            return false
                        }
                        AppReplacement.inProgress = true  // nothing new starts from here (`isReplacingApp`)
                        self.uiState.updatePhase = .installing
                        return true
                    }
                }, relaunchFailed: { [weak self] in
                    // Installed but not restarted (2026-10-07): never leave everything refused.
                    DispatchQueue.main.async { [weak self] in
                        AppReplacement.inProgress = false
                        // This copy still reads as the old version: do not reinstall it at every pause.
                        self?.rejectedUpdate = version
                        self?.uiState.isUpdating = false
                        self?.uiState.updatePhase = nil
                        self?.sendNotification(title: "Aggiornamento installato, app non ripartita",
                                               body: "Chiudi \(AppIdentity.name) e riaprilo per usare la nuova versione.")
                    }
                })
            } catch AutoUpdater.UpdateError.needsInstaller(let pkg) {
                DispatchQueue.main.async {
                    self?.uiState.isUpdating = false
                    self?.uiState.updatePhase = nil
                    NSWorkspace.shared.open(pkg)
                    self?.sendNotification(title: "Conferma l'aggiornamento",
                                           body: "Si apre l'Installer: serve la password una volta sola. Poi gli aggiornamenti si installano da soli.")
                }
            } catch AutoUpdater.UpdateError.postponed {
                Log.info("Update \(version) postponed: the disk became busy during the download")
                DispatchQueue.main.async { [weak self] in
                    self?.uiState.isUpdating = false
                    self?.uiState.updatePhase = nil
                    if byHand { self?.updateRequestedByHand = true }
                    if userInitiated {
                        self?.sendNotification(title: "Aggiornamento rimandato",
                                               body: "Un backup o un ripristino è in corso, o non riesco a verificarlo: aggiorno appena finisce.")
                    }
                }
            } catch {
                Log.error("Update failed: \(error.localizedDescription)")
                let permanent = (error as? AutoUpdater.UpdateError)?.isPermanent ?? false
                DispatchQueue.main.async {
                    AppReplacement.inProgress = false
                    self?.uiState.isUpdating = false
                    self?.uiState.updatePhase = nil
                    if permanent { self?.rejectedUpdate = version }
                    // Network hiccups on an automatic attempt stay quiet: the next tick retries.
                    if byHand || permanent {
                        self?.sendNotification(title: "Aggiornamento non installato", body: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func handleRequestUpdateMenu() {
        let menu = NSMenu()
        let fmt = DateFormatter(); fmt.dateFormat = "dd/MM HH:mm"
        let checked = AutoUpdater.lastCheck.map { "ultimo controllo \(fmt.string(from: $0))" } ?? "mai controllato"
        let info = NSMenuItem(title: "Versione \(AutoUpdater.currentVersion) · \(checked)", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        let now = NSMenuItem(title: "Cerca aggiornamenti ora", action: #selector(checkUpdatesNow), keyEquivalent: "")
        now.target = self
        menu.addItem(now)
        let auto = NSMenuItem(title: "Installa automaticamente", action: #selector(toggleAutoInstall), keyEquivalent: "")
        auto.target = self
        auto.state = AutoUpdater.autoInstall ? .on : .off
        menu.addItem(auto)
        if let button = statusItem.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.frame.height + 4), in: button)
        }
    }

    @objc private func checkUpdatesNow() {
        Task { [weak self] in
            let found = await AutoUpdater.checkForUpdate()
            DispatchQueue.main.async {
                guard let self else { return }
                if let found {
                    self.uiState.updateAvailable = found
                    self.installUpdate(found, userInitiated: true)
                } else {
                    self.sendNotification(title: "Nessun aggiornamento",
                                          body: "Hai già l'ultima versione (\(AutoUpdater.currentVersion)).")
                }
            }
        }
    }

    @objc private func toggleAutoInstall() {
        AutoUpdater.autoInstall.toggle()
        uiState.autoInstallUpdates = AutoUpdater.autoInstall
    }

    // MARK: - Volume notifications

    @objc private func volumeChanged() {
        pollStatus()
        refreshRecoveryAppOnDisk()
    }

    /// The installed version, unencrypted, at the top of the backup disk: a just-updated app
    /// copies itself there as soon as the disk is attached (only the installed copy does).
    private func refreshRecoveryAppOnDisk() {
        guard !uiState.isEjecting, !recoveryCopying, !isBusyForUpdate, Date() >= recoveryRetryAfter,
              AutoUpdater.isInstalledCopy, let disk = config?.diskURL,
              BackupEngine.isVolumeReallyMounted(disk.path) else { return }
        recoveryCopying = true
        let completed = uiState.status?.lastCompleted ?? ""
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let success = EnvironmentSnapshot.refreshRecoveryApp(onDisk: disk)
            DispatchQueue.main.async { [weak self, success] in
                guard let self else { return }
                self.recoveryCopying = false
                if success { self.lastRecoveryCompletion = completed }
                else { self.recoveryRetryAfter = Date().addingTimeInterval(300) }
            }
        }
    }

    // MARK: - Status polling

    private func pollStatus(forceProtection: Bool = false) {
        refreshLoginItemStatus()
        guard !uiState.isEjecting else { return }
        if let disk = config?.diskURL {
            uiState.reconcileEjection(diskMounted: BackupEngine.isVolumeReallyMounted(disk.path))
        }
        openStoreInBackground()
        compactStoreIfNeeded()
        let accessible = refreshBackupAccess()
        // A NAS is disconnected between backups on purpose: that is not a missing disk.
        let onNAS = config?.encryption.networkShare != nil
        let newState: AppState = config != nil && !accessible && !onNAS ? .diskAbsent : statusManager.poll(config: config)
        // F-14: don't clobber .stopping/.restoring set by action handlers
        if newState != .running || (uiState.appState != .stopping && uiState.appState != .restoring) {
            iconManager.setState(newState)
            uiState.appState = newState
        }
        uiState.status = statusManager.lastStatus
        uiState.config = config
        uiState.onBattery = PowerGate.currentSource() != .ac
        // F-19: update cached disk-state values (disk I/O here, not in SwiftUI render)
        if storeAnswering {
            uiState.cachedHasBackups = accessible && config.map {
                !SnapshotCatalog.list(at: URL(fileURLWithPath: $0.destination.path)).isEmpty
            } == true
        }
        uiState.cachedCanUndo = RestoreEngine.hasPreRestoreBackup() || latestUndoDir() != nil
        refreshProtection(force: forceProtection)
        if let completed = uiState.status?.lastCompleted, !completed.isEmpty, completed != lastPendingCompletion {
            // A backup just ended (from the menu or from the schedule): look again at what is next.
            let firstLook = lastPendingCompletion.isEmpty
            lastPendingCompletion = completed
            if !firstLook { refreshPendingAutomatic(force: true) }
            enforceSpaceLimit()
        }
        // Before the recovery copy: the updated app makes its own copy after relaunching.
        updateRetry.observe(busy: isDiskBusy || websites.holdsTheApp, pending: uiState.updateAvailable,
                            allowed: (AutoUpdater.autoInstall || updateRequestedByHand) && AutoUpdater.isInstalledCopy,
                            rejected: rejectedUpdate)
        if let completed = uiState.status?.lastCompleted, !completed.isEmpty,
           completed != lastRecoveryCompletion {
            refreshRecoveryAppOnDisk()
        }
        updateVisibleProgressPolling()
        releaseIdleNAS()
        catchUpNASBackup()
        resumeCleanupIfNeeded()
        // Last: a backup or a cleanup that starts now comes before a website.
        websites.poll(isMacIdle: !uiState.isRunning && !isDiskBusy && !uiState.isUpdating)
    }

    /// More than one scheduled interval plus 2 hours since the last complete backup.
    nonisolated static func backupIsOverdue(lastComplete: Date?, intervalMinutes: Int?, now: Date = Date()) -> Bool {
        let interval = TimeInterval((intervalMinutes ?? 24 * 60) * 60)
        return lastComplete.map { now.timeIntervalSince($0) > interval + 2 * 3600 } ?? true
    }

    /// A scheduled backup that could not run (away from home for a NAS; for a disk, 2026-12-10:
    /// the Mac woke for two minutes at night, the disk was not there yet, the run failed and the
    /// next try was a day later) is done as soon as the disk or NAS is there again: at most one
    /// check every 30 minutes, only with a schedule on, on wall power and nothing running.
    private func catchUpNASBackup() {
        guard let config, uiState.schedule?.installed == true,
              !uiState.isRunning, !isDiskBusy, !nasConnecting, PowerGate.scheduledBackupAllowed(),
              Date().timeIntervalSince(lastNASCatchUpCheck) > 1800,
              Self.backupIsOverdue(lastComplete: uiState.protection?.lastCompleteDate,
                                   intervalMinutes: uiState.schedule?.intervalMinutes) else { return }
        lastNASCatchUpCheck = Date()
        guard let share = config.encryption.networkShare else {
            guard storeAnswering, BackupEngine.isVolumeReallyMounted(config.diskURL.path) else { return }
            Log.info("The backup disk is connected and the last complete backup is old: starting it now")
            handleRequestBackup()
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self, share] in
            let reachable = NAS.boundary.reachable(share.host, NAS.reachTimeout)
            DispatchQueue.main.async { [weak self, reachable] in
                guard let self, reachable, !self.uiState.isRunning else { return }
                Log.info("NAS \(share.label) answers again and the last backup is old: starting it now")
                self.handleRequestBackup()
            }
        }
    }

    /// Snapshot manifests live on the backup disk: read them at most every 20 s (or right
    /// after a backup), never from SwiftUI's render path.
    private func refreshProtection(force: Bool) {
        guard let config, force || Date().timeIntervalSince(lastProtectionRefresh) > 20 else { return }
        lastProtectionRefresh = Date()
        let dest = URL(fileURLWithPath: config.destination.path)
        let cfg = config
        DispatchQueue.global(qos: .utility).async {
            let summary: ProtectionSummary?
            if FileManager.default.fileExists(atPath: dest.path) {
                let briefs = ProtectionSummary.briefs(destination: dest)
                if cfg.encryption.networkShare != nil { ProtectionSummary.saveCache(briefs) }
                summary = ProtectionSummary.build(briefs: briefs)
            } else if cfg.encryption.networkShare != nil, let cached = ProtectionSummary.cachedBriefs() {
                summary = ProtectionSummary.build(briefs: cached)   // NAS disconnected: what the last look saw
            } else { summary = nil }
            let sources = Set(cfg.source.paths.map { ConfigDiscovery.expand($0) })
            let ignored = Set(cfg.coverage.ignore.map { ConfigDiscovery.expand($0) })
            let dbs = Set(cfg.databases.sqlite.map { ConfigDiscovery.expand($0) })
            let gaps = (StatusWriter().readCoverage()?.gaps ?? []).filter { gap in
                let p = ConfigDiscovery.expand(gap.path)
                return !sources.contains(p) && !ignored.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) && !dbs.contains(p)
            }
            DispatchQueue.main.async {
                if let summary { self.uiState.protection = summary }
                self.uiState.coverageGaps = gaps
            }
        }
    }

    /// What the next backup will add by itself, shown read-only in the menu. Discovery walks
    /// folders, so it runs in the background, never while a backup runs and at most every
    /// ten minutes unless something changed.
    private func refreshPendingAutomatic(force: Bool) {
        guard config != nil, !uiState.isRunning, !pendingRefreshRunning,
              force || Date().timeIntervalSince(lastPendingRefresh) > 600 else { return }
        pendingRefreshRunning = true
        lastPendingRefresh = Date()
        DispatchQueue.global(qos: .utility).async {
            // The saved settings, not the copy loaded at launch: they may have been edited since.
            // The databases come from the last backup's audit: walking every source again takes minutes.
            let known = StatusWriter().readCoverage()?.gaps ?? []
            let pending = (try? Config.load(from: Config.defaultPath))
                .map { AutomaticCoverage.pending(config: $0, knownDatabaseGaps: known) } ?? []
            // Already in the settings but not yet recorded by a snapshot (the run that added them did
            // not start): they are still coming.
            let owed = StatusWriter().readPendingAdditions().map {
                CoverageGap(kind: .folder, path: $0, lastModified: "", approximateBytes: 0)
            }
            let coming = owed + pending.filter { gap in !owed.contains { $0.path == gap.path } }
            DispatchQueue.main.async {
                self.pendingRefreshRunning = false
                self.uiState.pendingAutomatic = coming
            }
        }
    }

    private func latestUndoDir() -> URL? {
        let base = RestoreEngine.preRestoreBaseURL
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []).sorted()
        return names.reversed().map { base.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("undo.json").path) }
    }

    // MARK: - 3.0: restore center and coverage

    private func handleOpenRestoreCenter() {
        guard requireBackupAccess(restoring: true), let config else { return }
        openRestoreCenter(destination: URL(fileURLWithPath: config.destination.path), tab: .file)
    }

    private func openRestoreCenter(destination: URL, tab: RestoreCenterModel.Tab) {
        guard !uiState.isEjecting, !uiState.isCleaning, !uiState.isRunning, !isReplacingApp,
              BackupEngine.isVolumeReallyMounted(destination.path),
              FileManager.default.fileExists(atPath: destination.path) else {
            sendNotification(title: "Ripristino non disponibile",
                             body: "Collega il disco di backup e attendi che le operazioni in corso finiscano.")
            return
        }
        popover.performClose(nil)
        // Still working with its window closed: show that one again rather than a second restore beside it.
        if let wc = restoreCenterWC, wc.window?.isVisible == true
            || restoreCenterModel?.isWriting == true {
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = RestoreCenterModel(destination: destination, config: config)
        model.tab = tab
        model.onAdvanced = { [weak self] in
            self?.restoreCenterWC?.window?.close()
            self?.handleRequestRestore()
        }
        model.onDone = { [weak self] r in
            self?.uiState.restoreResult = RestoreResultSummary(restored: r.restored, overwritten: r.overwritten,
                                                               failed: r.failed, backedUpTo: r.backedUpTo)
            self?.pollStatus()
        }
        let wc = RestoreCenterWindowController(model: model)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        restoreCenterWC = wc
        restoreCenterModel = model
    }

    private func handleCoverage(_ gap: CoverageGap, ignore: Bool) {
        guard var pending = freshConfig() else { return }
        if ignore {
            if !pending.coverage.ignore.contains(gap.path) { pending.coverage.ignore.append(gap.path) }
        } else if gap.kind == .database {
            if !pending.databases.sqlite.contains(gap.path) { pending.databases.sqlite.append(gap.path) }
        } else if !pending.source.paths.contains(gap.path) {
            pending.source.paths.append(gap.path)
        }
        do {
            try pending.save(to: Config.defaultPath)
            config = pending
            uiState.config = pending
            uiState.coverageGaps.removeAll { $0.path == gap.path }
            Log.info("Coverage: \(ignore ? "ignored" : "added") \(gap.path)")
            refreshPendingAutomatic(force: true)
        } catch {
            Log.error("Cannot save coverage change: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func sendNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - NSPopoverDelegate

extension AppDelegate: NSPopoverDelegate {
    func popoverDidShow(_ notification: Notification) {
        updateVisibleProgressPolling()
        refreshPendingAutomatic(force: false)
    }

    func popoverDidClose(_ notification: Notification) {
        stopWatchingForOutsideClick()
        visibleProgressTimer?.invalidate()
        visibleProgressTimer = nil
    }
}
