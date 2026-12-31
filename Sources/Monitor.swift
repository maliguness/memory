import AppKit
import Combine
import ServiceManagement

@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var memory: SystemMemory? { didSet { panel.memory = memory } }
    @Published private(set) var applications: ApplicationSample? {
        didSet { if applications == nil { panel.data = nil; panel.openApps = [] } }
    }
    @Published private(set) var interval: Int { didSet { panel.interval = interval } }
    @Published private(set) var protectedApps: [String: String] { didSet { panel.protectedApps = protectedApps } }
    @Published private(set) var loginStatus: SMAppService.Status = .notRegistered {
        didSet { panel.loginStatus = loginStatus }
    }
    @Published private(set) var loginError: String? { didSet { panel.loginError = loginError } }
    @Published private(set) var quitMessage: String?
    @Published private(set) var quitting: ProcessIdentity?
    @Published private(set) var forceTarget: QuitTarget?

    var isQuitting: Bool { quitting != nil }
    private var quitEnded: ContinuousClock.Instant?
    /// A closing application hands its focus on, during the close or just after it. That is Memory's
    /// own doing, not the user leaving the panel.
    var holdsPanel: Bool {
        isQuitting || quitEnded.map { ContinuousClock.now - $0 < .seconds(2) } == true
    }
    /// What the panel reads; this object fills it and takes its requests.
    let panel = PanelState()
    /// The one store of the user's choices in this process.
    private let preferences = PreferenceStore(file: PreferenceStore.defaultFile)
    private let sessions = SessionModel()
    private var history = MemoryHistory()

    var statusChanged: ((MenuStatus) -> Void)?
    var quitClosed: (() -> Void)?
    private let defaults = UserDefaults.standard
    private let workspace = NSWorkspace.shared
    private var visible = false
    private var sleeping = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var pressureSource: DispatchSourceMemoryPressure?
    private var fallbackPressure: Pressure?
    private var heldForeground: ForegroundKey?
    private var watch = ForegroundWatch(since: Date())
    var foregroundHistory: ForegroundHistory { watch.history }
    private var sampling = false
    private var needsRefresh = false
    private var revision = 0
    private var menu = MenuStatusChange()
    private var schedule = SamplingSchedule()
    private let forkWatcher = ForkWatcher()

    init() {
        let saved = UserDefaults.standard.integer(forKey: "interval")
        interval = [2, 5, 10, 15, 30].contains(saved) ? saved : 5
        protectedApps = UserDefaults.standard.dictionary(forKey: "protectedApps") as? [String: String] ?? [:]
        panel.interval = interval
        panel.protectedApps = protectedApps
        panel.actions = actions()
    }

    private func actions() -> PanelActions {
        var actions = PanelActions()
        actions.quit = { [weak self] target, riskConfirmed, force in
            self?.quit(target, riskConfirmed: riskConfirmed, force: force)
        }
        actions.clearNotice = { [weak self] in self?.clearQuitMessage() }
        actions.setNeverSuggest = { [weak self] never, subject in
            self?.changePreferences { try $0.setNeverSuggest(never, subject) }
        }
        actions.snooze = { [weak self] subject, until in
            self?.changePreferences { try $0.snooze(subject, until: until) }
        }
        actions.reset = { [weak self] what, confirmed in
            self?.changePreferences { try $0.reset(what, confirmed: confirmed) }
        }
        actions.setName = { [weak self] name, key in self?.changePreferences { try $0.setName(name, for: key) } }
        actions.setInterval = { [weak self] in self?.setInterval($0) }
        actions.protect = { [weak self] app in
            self?.protectedApps[app.id] = app.name
            self?.saveProtection()
        }
        actions.unprotect = { [weak self] in self?.unprotect($0) }
        actions.setLaunchAtLogin = { [weak self] in self?.setLaunchAtLogin($0) }
        actions.openLoginSettings = { [weak self] in self?.openLoginSettings() }
        actions.openFullDiskSettings = {
            let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
            if let url = URL(string: address) { NSWorkspace.shared.open(url) }
        }
        actions.openActivityMonitor = {
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                configuration: NSWorkspace.OpenConfiguration())
        }
        // A PID that changed hands, or cannot be checked, is not copied.
        actions.copy = { identity, detail in
            guard PIDCheck.of(identity) == .same else { return false }
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(detail.text(), forType: .string)
        }
        actions.copyPID = { identity in
            guard PIDCheck.of(identity) == .same else { return false }
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(String(identity.pid), forType: .string)
        }
        actions.openFiles = { IdentityEngine.shared.openFiles(of: $0)?.summary }
        actions.isInFront = { [weak self] in self?.isInFront($0) ?? false }
        actions.reread = { [weak self] asked, since in
            await self?.reread(asked, since: since) ?? QuitReading(info: nil)
        }
        actions.activeClaudeSessions = { [sessions] in
            await Task.detached(priority: .utility) {
                sessions.snapshot(ProcessRecord.collect()).activeDesktopSessions
            }.value
        }
        actions.quitMemory = { NSApp.terminate(nil) }
        return actions
    }

    private func changePreferences(_ change: (PreferenceStore) throws -> Void) {
        do {
            try change(preferences)
        } catch {
            let message = switch error as? PreferenceStore.Failure {
            case .unreadable: "Tercihler okunamıyor; değiştirilemedi."
            case .full: "Tercih listesi dolu; kaydedilemedi."
            case .busy: "Tercihler şu an kullanımda; yeniden deneyin."
            case .unconfirmed: "Onay verilmediği için sıfırlanmadı."
            case nil: "Tercih kaydedilemedi."
            }
            panel.notice = PanelNotice(text: message, failed: true)
        }
        refresh()
    }

    private func publishNotice(failed: Bool = false) {
        panel.isQuitting = isQuitting
        panel.notice = quitMessage.map { PanelNotice(text: $0, failed: failed, forceTarget: forceTarget) }
    }

    func start() {
        if let initial = workspace.frontmostApplication { becameForeground(initial) }
        let center = workspace.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                            object: workspace, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.becameForeground(app)
            }
        })
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: workspace, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.visible else { return }
                    self.refresh()
                }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification,
                                            object: workspace, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleeping = true
                self.forkWatcher.pause()
                self.revision += 1
                self.timer?.invalidate()
                self.applications = nil
                self.watch.deactivate(at: Date())
                self.fallbackPressure = nil
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification,
                                            object: workspace, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleeping = false
                self.forkWatcher.resume()
                self.watch.interrupted(until: Date())
                if let front = self.workspace.frontmostApplication { self.becameForeground(front) }
                self.resetTimer()
                self.refresh()
            }
        })

        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let data = self.pressureSource?.data else { return }
                if data.contains(.critical) { self.fallbackPressure = .critical }
                else if data.contains(.warning) { self.fallbackPressure = .warning }
                else if data.contains(.normal) { self.fallbackPressure = .normal }
                self.refresh()
            }
        }
        pressureSource = pressure
        pressure.activate()
        resetTimer()
        refresh()
    }

    func setPanelVisible(_ value: Bool) {
        guard visible != value else { return }
        visible = value
        revision += 1
        if value {
            // The panel cannot be opened while asleep, so a wake notification that never came is moot.
            if sleeping {
                sleeping = false
                forkWatcher.resume()
            }
            heldForeground = workspace.frontmostApplication.flatMap(ForegroundKey.init) ?? foregroundHistory.current
            updateLoginStatus()
        } else {
            heldForeground = nil
            applications = nil
            PanelIcons.clear()
            panel.hoverEpoch += 1
            // Out of sight, so that the change of screen is never seen.
            panel.returnHome()
        }
        resetTimer()
        refresh()
    }

    func setInterval(_ value: Int) {
        guard [2, 5, 10, 15, 30].contains(value) else { return }
        interval = value
        defaults.set(value, forKey: "interval")
        resetTimer()
        refresh()
    }

    func protect(_ app: WorkspaceApp) {
        protectedApps[app.bundleID] = app.name
        saveProtection()
    }

    func unprotect(_ bundleID: String) {
        protectedApps.removeValue(forKey: bundleID)
        saveProtection()
    }

    func updateLoginStatus() {
        loginStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "Oturum açma ayarı değiştirilemedi."
        }
        updateLoginStatus()
    }

    func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Reached only through the panel's confirmation, which looks again first.
    private func quit(_ target: QuitTarget, riskConfirmed: Bool = false, force: Bool = false) {
        guard !isQuitting, !force || (riskConfirmed && forceTarget == target) else { return }
        forceTarget = nil
        let label = target.label
        quitMessage = "\(label) doğrulanıyor…"
        quitting = target.identity
        publishNotice()
        Task {
            let result: QuitOutcome
            switch target.route {
            case .application(let identity):
                if let app = NSRunningApplication(processIdentifier: identity.process.pid) {
                    result = await Termination(workspace: workspace).request(
                        target: identity, original: app, force: force,
                        protectedIDs: { Set(self.protectedApps.keys) }, heldForeground: { self.heldForeground },
                        riskConfirmed: riskConfirmed)
                } else {
                    result = .blocked("Uygulama artık çalışmıyor.")
                }
            case .process(let process):
                let protected = Set(protectedApps.keys)
                result = await Task.detached(priority: .utility) {
                    await process.request(protectedIDs: protected, riskConfirmed: riskConfirmed, force: force)
                }.value
            }
            switch result {
            case .closed:
                quitMessage = "\(label) kapandı."
            case .blocked(let reason):
                quitMessage = "\(label) kapatılmadı. \(reason)"
            case .rejected:
                quitMessage = "\(label) için kapatma isteği gönderilemedi."
                if !force, !target.isClaudeApp { forceTarget = target }
            case .waiting:
                let check = if case .application = target.route { " Kaydetme veya onay penceresini kontrol et." } else { "" }
                quitMessage = "\(label) hâlâ çalışıyor." + check
                if !force, !target.isClaudeApp { forceTarget = target }
            }
            quitting = nil
            quitEnded = .now
            publishNotice(failed: result != .closed)
            if result == .closed { quitClosed?() }
            refresh()
        }
    }

    func clearQuitMessage() {
        quitMessage = nil
        forceTarget = nil
        publishNotice()
    }

    private func saveProtection() {
        defaults.set(protectedApps, forKey: "protectedApps")
        refresh()
    }

    private func becameForeground(_ app: NSRunningApplication) {
        guard let key = ForegroundKey(app) else { return }
        watch.activate(key, at: Date())
        if visible, app.processIdentifier != getpid() {
            heldForeground = key
            refresh()
        }
    }

    /// A closed panel still has to record Codex lineage, whatever refresh interval was chosen.
    private var cadence: Int { visible ? interval : min(interval, 10) }

    private func resetTimer() {
        timer?.invalidate()
        guard !sleeping else { return }
        // The watch is told of the new cadence before the first tick at it is due.
        watchForeground()
        let seconds = Double(cadence)
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = min(1, seconds * 0.15)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }


    /// Every sample passes here: what is in front goes into the history scoring reads, and a break in
    /// watching, told from two clocks rather than a notification, restarts the unused time.
    private func watchForeground() {
        let front = workspace.frontmostApplication.flatMap(ForegroundKey.init)
        guard watch.tick(front: front, at: Date(), next: .seconds(cadence)) != nil else { return }
        // In case the wake notification did not arrive. What was being sampled is from before.
        forkWatcher.resume()
        revision += 1
    }

    private func isInFront(_ target: QuitTarget) -> Bool {
        let pid = target.identity.pid
        return workspace.frontmostApplication?.processIdentifier == pid || heldForeground?.pid == pid
            || NSRunningApplication(processIdentifier: pid)?.isActive == true
    }

    /// A fresh sample and the same judgement the panel is drawn from, for one target about to be closed.
    private func reread(_ asked: TargetInfo, since: Date) async -> QuitReading {
        guard let target = asked.quit else { return QuitReading(info: nil) }
        watchForeground()
        let running = workspace.runningApplications
        let front = workspace.frontmostApplication.flatMap(ForegroundKey.init)
        let held = heldForeground
        let usage = foregroundHistory
        let protectedIDs = Set(protectedApps.keys)
        let previous = applications
        let pressure = memory?.pressure
        let preferences = preferences
        let sessions = sessions
        let (data, activeSessions) = await Task.detached(priority: .userInitiated) {
            let apps = running.compactMap(WorkspaceApp.init)
            let inventory = ProcessRecord.collect()
            let sample = ApplicationSample.collect(apps: apps, frontmost: front, heldForeground: held,
                                                   lastForeground: usage.last, protectedIDs: protectedIDs,
                                                   previous: previous, records: inventory)
            let records = sample.allProcesses.map(\.record)
            ActivityLedger.shared.observe(records, present: UserPresence.current())
            IdentityEngine.shared.observe(records)
            return Self.panelData(sample, inventory: inventory, apps: apps, front: front, held: held,
                                  usage: usage, protectedIDs: protectedIDs, pressure: pressure,
                                  preferences: preferences, sessions: sessions)
        }.value
        watchForeground()
        let pid = target.identity.pid
        return QuitReading(
            info: data.current(target) ?? data.info(asked.target), inFront: isInFront(target),
            usedSince: foregroundHistory.current?.pid == pid
                || foregroundHistory.last.contains { $0.key.pid == pid && $0.value > since },
            activeSessions: target.isClaudeApp ? activeSessions : 0)
    }

    /// The panel's values from one sample, and the Claude sessions seen at work in it.
    private nonisolated static func panelData(
        _ sample: ApplicationSample, inventory: [pid_t: ProcessRecord], apps: [WorkspaceApp],
        front: ForegroundKey?, held: ForegroundKey?, usage: ForegroundHistory, protectedIDs: Set<String>,
        pressure: Pressure?, preferences: PreferenceStore, sessions: SessionModel
    ) -> (PanelData, Int) {
        // Suggestions rest on the watched foreground history, which restarts after sleep.
        let choices = preferences.scoring()
        let reports = TaskDetectors.shared.reports()
        let targets = Scoring.targets(records: inventory, apps: apps, frontmost: front,
                                      held: held, history: usage, userProtected: protectedIDs)
        let snapshot = sessions.snapshot(inventory)
        let data = PanelBuilder.build(PanelInput(
            sample: sample, sessions: snapshot,
            ranked: Scoring.ranked(targets, reports: reports, preferences: choices, pressure: pressure),
            reports: reports, preferences: choices, name: { preferences.name(for: $0) }))
        return (data, snapshot.activeDesktopSessions)
    }

    private func refresh() {
        guard !sleeping else { return }
        // Before anything can put the sample off, and with the panel closed too.
        watchForeground()
        guard !sampling else {
            needsRefresh = true
            return
        }
        sampling = true
        let token = revision
        let detail = visible
        let fallback = fallbackPressure
        let protectedIDs = Set(protectedApps.keys)
        let previous = applications
        let held = heldForeground
        let schedule = schedule
        let forkWatcher = forkWatcher
        let forkTicket = forkWatcher.ticket
        let running = detail ? workspace.runningApplications : []
        let front = detail ? workspace.frontmostApplication.flatMap(ForegroundKey.init) : nil
        let preferences = preferences
        let sessions = sessions
        if detail {
            watch.keep(Set(running.compactMap(ForegroundKey.init)))
        }
        var lastFront = foregroundHistory.last
        if let front { lastFront[front] = Date() }
        let observed = lastFront
        let usage = foregroundHistory

        Task {
            let (summary, detailSample, data, nextSchedule, temperature) = await Task.detached(priority: .utility) {
                let memory = SystemMemory.collect(fallbackPressure: fallback)
                var schedule = schedule
                // With the panel closed, still record Codex lineage before a parent can exit.
                let scan = detail ? .none : schedule.closedPanel(at: .now, pressure: memory.pressure)
                if scan != .none {
                    let records = ProcessRecord.collect(withCounters: scan == .activity)
                    ProtectionLedger.shared.observe(records)
                    if scan == .activity {
                        ActivityLedger.shared.observe(records.values, present: UserPresence.current())
                    }
                    forkWatcher.watch(ForkWatcher.parents(in: records.values), ticket: forkTicket)
                    // Last, so that they cannot delay watching the parents.
                    if scan == .activity, schedule.signalsDue(at: .now, pressure: memory.pressure) {
                        SignalLedger.shared.observe(records.values)
                    }
                    IdentityEngine.shared.observe(records.values)
                    if scan == .activity { TaskDetectors.shared.enqueue(records.values) }
                }
                let workspaceApps = running.compactMap(WorkspaceApp.init)
                let inventory = detail ? ProcessRecord.collect() : [:]
                let apps = detail ? ApplicationSample.collect(apps: workspaceApps,
                                                               frontmost: front, heldForeground: held,
                                                               lastForeground: observed, protectedIDs: protectedIDs,
                                                               previous: previous, records: inventory) : nil
                var data: PanelData?
                if let apps {
                    let records = apps.allProcesses.map(\.record)
                    schedule.openPanel(at: .now)
                    ActivityLedger.shared.observe(records, present: UserPresence.current())
                    forkWatcher.watch(ForkWatcher.parents(in: records), ticket: forkTicket)
                    let due = schedule.signalsDue(at: .now, pressure: memory.pressure)
                    if due { SignalLedger.shared.observe(records) }
                    IdentityEngine.shared.observe(records)
                    if due { TaskDetectors.shared.enqueue(records) }

                    data = Self.panelData(apps, inventory: inventory, apps: workspaceApps, front: front,
                                          held: held, usage: usage, protectedIDs: protectedIDs,
                                          pressure: memory.pressure, preferences: preferences,
                                          sessions: sessions).0
                }
                // Read only while the panel is on screen.
                return (memory, apps, data, schedule, detail ? ChipTemperature.shared.read() : nil)
            }.value
            self.schedule = nextSchedule
            history.record(summary.used, at: Date())
            if token == revision, !sleeping {
                // Keep the hidden panel's summary current without publishing every sample.
                cachedSummary = summary
                if detail || memory == nil || menu.last?.percent != summary.percent {
                    memory = summary
                }
                if detail {
                    applications = detailSample
                    panel.update(data)
                    panel.history = history
                    panel.chipTemperature = temperature
                    panel.openApps = Self.openApps(detailSample)
                    panel.fullDiskGranted = FullDiskProbe.shared.level() == .fullDisk
                }
                if let status = menu.take(summary) { statusChanged?(status) }
            }
            sampling = false
            if needsRefresh {
                needsRefresh = false
                refresh()
            }
        }
    }

    private var cachedSummary: SystemMemory?

    func preparePanel() {
        // Reopened during the closing fade, the panel was never hidden.
        panel.returnHome()
        if let cachedSummary { memory = cachedSummary }
        panel.history = history
    }

    private static func openApps(_ sample: ApplicationSample?) -> [PanelApp] {
        let apps = Dictionary((sample?.rows ?? []).map { ($0.app.bundleID, $0.app.name) },
                              uniquingKeysWith: { first, _ in first })
        return apps.map { PanelApp(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
