import AppKit
import Foundation

// C6 shadow mode: watches for a long time and writes down only what changes. It observes: nothing is
// signalled or closed, and the preference file is only read. Process family and class, PIDs, fixed
// reasons, names app bundles declare and safe project folder names only: no session titles, command
// lines or paths.

extension WatchGap {
    var line: String {
        func span(_ seconds: Int) -> String { seconds >= 120 ? "\(seconds / 60) dk" : "\(seconds) sn" }
        let what = switch self {
        case .slept(let seconds): "Mac \(span(seconds)) uyudu"
        case .stalled(let seconds): "izleyici \(span(seconds)) çalışmadı"
        }
        return "ARA: \(what). Bu süre boşta sayılmaz; kullanılmama süresi yeniden ölçülüyor, "
            + "en az \(Int(Scoring.safeUnused / 60)) dakika Güvenli girişi olmaz."
    }
}

/// What has already been said, so that only changes are written.
struct WatchLog {
    private struct Key: Hashable {
        let identity: ProcessIdentity
        let app: Bool
    }

    private struct Seen: Hashable {
        let key: Key
        /// Without digits, so that "N dakikadır" is not a new reason every minute.
        let reason: String
    }

    private struct SessionMark {
        var state: SessionState
        var status: String
        var listening: String
        var project: String
        var memory: String
        var members: [SessionMember]
    }

    /// İnceleme entries below this are left out of the log; Güvenli is always written.
    static let reviewFloor: UInt64 = 50 * 1_048_576

    private var safe: [Key: String] = [:]
    private var reviewed: Set<Seen> = []
    private var sessions: [ProcessIdentity: SessionMark] = [:]

    mutating func suggestions(_ ranked: [(target: ScoringTarget, assessment: Assessment)],
                              appName: (String) -> String?) -> [String] {
        var lines: [String] = []
        var present: Set<Key> = []
        for (target, assessment) in ranked {
            guard let root = target.members.first else { continue }
            let key = Key(identity: root.identity, app: target.app != nil)
            present.insert(key)
            let label = Verify.targetLabel(target, appName: appName)
            let said = "\(label) \(Verify.gainText(assessment.gainCeiling)) · \(assessment.reason)"
            if assessment.tier == .safe {
                if safe.updateValue(label, forKey: key) == nil { lines.append("GÜVENLİ girdi: " + said) }
                continue
            }
            if safe.removeValue(forKey: key) != nil {
                lines.append("GÜVENLİ çıktı → \(assessment.tier.title): \(said)")
            }
            if assessment.tier == .review, (assessment.gainCeiling ?? .max) >= Self.reviewFloor,
               reviewed.insert(Seen(key: key, reason: assessment.reason.filter { !$0.isNumber })).inserted {
                lines.append("İNCELEME: " + said)
            }
        }
        for (key, label) in safe where !present.contains(key) {
            lines.append("GÜVENLİ hedef artık yok: " + label)
            safe[key] = nil
        }
        reviewed = reviewed.filter { present.contains($0.key) }
        return lines
    }

    /// `status` is the record's own status word and `listening` what the session's processes wait on.
    mutating func sessionChanges(_ snapshot: SessionSnapshot, records: [pid_t: ProcessRecord],
                                 status: (ProcessIdentity) -> String,
                                 listening: (SessionEntry) -> (main: String, others: Int)) -> [String] {
        var lines: [String] = []
        var appeared = false
        for session in snapshot.sessions {
            let ports = listening(session)
            let mark = SessionMark(
                state: session.state.value, status: status(session.id), listening: ports.main,
                project: session.project.value.map { $0.name ?? "(adı gösterilmiyor)" } ?? "(bilinmiyor)",
                memory: session.memory.value.text, members: session.members)
            let old = sessions.updateValue(mark, forKey: session.id)
            if let old, old.state == mark.state, old.status == mark.status, old.listening == mark.listening {
                continue
            }
            appeared = appeared || old == nil
            let change = old.map { "OTURUM değişti: PID \(session.id.pid) \($0.state.title) → " }
                ?? "OTURUM göründü: PID \(session.id.pid) "
            lines.append("\(change)\(mark.state.title) (\(session.state.confidence.sessionLabel)) · "
                + "\(session.origin.value.title), proje \(mark.project), kimlik "
                + "\(session.identification.confidence.sessionLabel) · kayıt durumu \(mark.status) · "
                + "\(session.members.count) süreç, \(mark.memory) · \(mark.listening), "
                + "dinleyen alt süreç \(ports.others) · \(session.state.reason)")
        }
        let present = Set(snapshot.sessions.map(\.id))
        var gone = false
        for (id, mark) in sessions where !present.contains(id) {
            gone = true
            sessions[id] = nil
            let left = mark.members.filter {
                $0.record.identity != id && records[$0.record.identity.pid]?.identity == $0.record.identity
            }
            let names = left.map { "PID \($0.record.identity.pid) \($0.family.rawValue)" }.joined(separator: ", ")
            lines.append("OTURUM listeden çıktı: PID \(id.pid), proje \(mark.project), son bellek \(mark.memory) · "
                + (records[id.pid]?.identity == id ? "süreç hâlâ çalışıyor" : "süreç kapandı") + " · "
                + (left.isEmpty ? "alt süreçlerinden çalışan yok" : "hâlâ çalışan alt süreçleri: " + names))
        }
        if appeared || gone { lines.append(Self.totals(snapshot)) }
        return lines
    }

    static func totals(_ snapshot: SessionSnapshot) -> String {
        "BELLEK: oturumlar \(SessionMemory(snapshot.sessions.flatMap(\.members).map(\.footprint)).text); "
            + "ortak Claude \(snapshot.sharedMemory.text); kopmuş \(snapshot.detached.count) süreç, "
            + snapshot.detachedMemory.text
    }
}

extension Verify {
    /// How often the watch ticks; a tick later than this plus `ForegroundWatch.slack` is a gap, as in the app.
    static let watchPeriod = Duration.seconds(10)

    static func watchGapTests() throws {
        func gap(_ elapsed: Int, _ awake: Int) -> WatchGap? {
            WatchGap.between(elapsed: .seconds(elapsed), awake: .seconds(awake))
        }
        var watched = ForegroundWatch(since: Date(timeIntervalSince1970: 0))
        let wall = ContinuousClock.now, awake = SuspendingClock.now
        func tick(_ seconds: Int) -> WatchGap? {
            watched.tick(front: nil, at: Date(timeIntervalSince1970: Double(seconds)), next: watchPeriod,
                         wall: wall + .seconds(seconds), awake: awake + .seconds(seconds))
        }
        try check(tick(0) == nil && tick(10) == nil && tick(21) == nil && tick(34) == .stalled(13),
                  "a tick of the watch later than its period and the slack is a gap")
        try check(gap(3_610, 10) == .slept(3_600) && gap(3_700, 100) == .slept(3_600) && gap(90, 90) == .stalled(90),
                  "sleep is told from the clocks, and a stall while awake apart from it")
        try check(WatchGap.slept(3_600).line.hasPrefix("ARA: Mac 60 dk uyudu")
                    && WatchGap.stalled(90).line.contains("izleyici 90 sn çalışmadı"),
                  "a gap is written down with its length")
    }

    static func watchLogTests() throws {
        func identity(_ pid: pid_t) -> ProcessIdentity {
            ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 100, startMicros: 0)
        }
        func item(_ pid: pid_t, _ tier: SuggestionTier, _ reason: String = "Sessiz.",
                  _ gain: UInt64? = WatchLog.reviewFloor) -> (target: ScoringTarget, assessment: Assessment) {
            let member = ScoringMember(identity: identity(pid), family: .python, kind: .script)
            return (ScoringTarget(members: [member], name: "gizliad"),
                    Assessment(tier: tier, reason: reason, safety: 0.5, gainCeiling: gain))
        }
        var log = WatchLog()
        func say(_ items: [(target: ScoringTarget, assessment: Assessment)]) -> [String] {
            log.suggestions(items) { _ in nil }
        }
        let first = say([item(1, .safe), item(2, .review, "3 dakikadır bekliyor."),
                         item(3, .review, "Sessiz.", 1), item(4, .excluded)])
        try check(first.count == 2 && first[0].hasPrefix("GÜVENLİ girdi") && first[1].hasPrefix("İNCELEME")
                    && !first.joined().contains("gizliad"),
                  "the watch log writes new safe and large review targets, by class and never by task name")
        try check(say([item(1, .safe), item(2, .review, "4 dakikadır bekliyor.")]).isEmpty,
                  "an unchanged suggestion is not written again, nor one whose minutes alone moved")
        let left = say([item(1, .excluded, "İşlemci veya disk etkinliği var.")])
        _ = say([item(1, .safe)])
        try check(left.count == 1 && left[0].hasPrefix("GÜVENLİ çıktı → Öneri dışı")
                    && say([]).first?.hasPrefix("GÜVENLİ hedef artık yok") == true,
                  "leaving the safe tier and disappearing from it are both written")

        func record(_ pid: pid_t) -> ProcessRecord {
            ProcessRecord(identity: identity(pid), parent: 1, flags: 0, path: "/usr/local/bin/claude",
                          name: "claude", counters: ProcessCounters(footprint: 1, cpu: 0, diskRead: 0, diskWrite: 0))
        }
        func snapshot(_ state: SessionState) -> SessionSnapshot {
            let members = [record(10), record(11)].map {
                SessionMember(record: $0, depth: 0, family: .claudeCode, link: .tree, parentName: nil)
            }
            return SessionSnapshot(sessions: [SessionEntry(
                id: identity(10), title: "gizlibaslik", origin: SessionClaim(.desktop, .verified, ""),
                identification: SessionClaim(true, .verified, ""), interactive: true, sessionID: nil, hostID: nil,
                project: SessionClaim(nil, .unknown, ""), members: members,
                memory: SessionClaim(SessionMemory(members.map(\.footprint)), .verified, ""),
                state: SessionClaim(state, .likely, "Gerekçe."))], shared: [], detached: [])
        }
        func watched(_ state: SessionState, _ word: String = "idle") -> [String] {
            log.sessionChanges(snapshot(state), records: [:], status: { _ in word },
                               listening: { _ in ("ana süreç dinlemiyor", 0) })
        }
        let appeared = watched(.waiting), same = watched(.waiting), changed = watched(.waiting, "other")
        let gone = log.sessionChanges(SessionSnapshot(sessions: [], shared: [], detached: []),
                                      records: [11: record(11)], status: { _ in "" },
                                      listening: { _ in ("", 0) })
        try check(appeared.count == 2 && same.isEmpty && changed.count == 1
                    && gone.first?.contains("hâlâ çalışan alt süreçleri: PID 11") == true
                    && !(appeared + changed + gone).joined().contains("gizlibaslik"),
                  "session changes are written once, without the title, with what outlives a closed session")
    }

    private static func timestamp() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format.string(from: Date())
    }

    /// Opened for every write, so that the log survives being looked at or moved.
    private static func append(_ lines: [String], to path: String) throws {
        guard !lines.isEmpty else { return }
        let time = timestamp()
        let text = lines.map { time + " " + $0 + "\n" }.joined()
        let file = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw VerificationFailure(description: "rapor dosyası açılamadı") }
        defer { close(file) }
        let data = Data(text.utf8)
        let written = data.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
        guard written == data.count else { throw VerificationFailure(description: "rapor dosyasına yazılamadı") }
        print(text, terminator: "")
        fflush(stdout)
    }

    /// Only the record's status word, to learn what a session waiting for a permission writes there.
    /// The model has already validated the record; nothing else in it is kept.
    private static func statusWord(_ identity: ProcessIdentity) -> String {
        let path = FileManager.default.homeDirectoryForCurrentUser.path + "/.claude/sessions/\(identity.pid).json"
        return autoreleasepool {
            let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { return "okunamadı" }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            guard let data = try? handle.read(upToCount: 65_536),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "okunamadı"
            }
            guard let word = object["status"] as? String else { return "yok" }
            let plain = !word.isEmpty && word.count <= 24
                && word.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "_" || $0 == "-") }
            return plain ? word : "tanınmayan biçim"
        }
    }

    /// Whether a process takes connections: a listening port or socket, or a named local datagram
    /// socket, which the port list does not hold. nil when that could not be read.
    private static func listens(_ record: ProcessRecord) -> Bool? {
        let pid = record.identity.pid
        guard let files = Descriptors.list(pid), let ports = Descriptors.listening(pid, files) else { return nil }
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        var info = socket_fdinfo()
        var accepts = false
        for file in files where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            errno = 0
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                if errno == EBADF || errno == ENOENT || errno == ENOTSOCK { continue }
                return nil
            }
            accepts = accepts || Int32(info.psi.soi_options) & SO_ACCEPTCONN != 0
                || info.psi.soi_family == AF_UNIX && info.psi.soi_type == SOCK_DGRAM
                    && info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path.0 != 0
        }
        guard ProcessRecord.link(pid)?.identity == record.identity else { return nil }
        return !ports.isEmpty || accepts
    }

    /// Port numbers and protocol only, no addresses.
    private static func listening(_ session: SessionEntry) -> (main: String, others: Int) {
        let others = session.members.filter {
            $0.record.identity != session.id && listens($0.record) == true
        }.count
        guard let main = session.members.first(where: { $0.record.identity == session.id }),
              let any = listens(main.record),
              let ports = SignalLedger.shared.signals(for: session.id)?.listening else {
            return ("ana süreç dinlemesi okunamadı", others)
        }
        let tcp = ports.filter { $0.proto == .tcp }.map(\.port).sorted().map(String.init)
        var parts: [String] = []
        if !tcp.isEmpty { parts.append("TCP " + tcp.joined(separator: "/")) }
        if ports.contains(where: { $0.proto == .udp }) { parts.append("UDP") }
        if parts.isEmpty, any { parts.append("yalnız yerel soket") }
        return (parts.isEmpty ? "ana süreç dinlemiyor" : "ana süreç dinliyor: " + parts.joined(separator: ", "),
                others)
    }

    /// Samples as Memory does with its panel closed, and writes changes to a new file in .build/c6.
    @MainActor
    static func watch(minutes: Int) async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path
        // The frozen C6 copy is built from .build/c6/tree and writes beside it.
        let folder = project.hasSuffix("/.build/c6/tree") ? String(project.dropLast("/tree".count)) : project + "/.build/c6"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let stampFormat = DateFormatter()
        stampFormat.locale = Locale(identifier: "en_US_POSIX")
        stampFormat.dateFormat = "yyyyMMdd-HHmmss"
        let file = "\(folder)/rapor-\(stampFormat.string(from: Date())).log"
        print("Rapor dosyası: \(file)\nDurdurmak için Ctrl-C.")

        var identification = IdentityEngine.Environment()
        identification.access = { .standard }
        let engine = IdentityEngine(environment: identification)
        var sources = TaskDetectors.Environment()
        sources.info = { engine.info(for: $0) }
        let detectors = TaskDetectors(environment: sources)
        var sessionSources = SessionModel.Environment()
        sessionSources.info = { engine.info(for: $0) }
        sessionSources.access = { .standard }
        let model = SessionModel(environment: sessionSources)
        let paths = PathGuard(home: FileManager.default.homeDirectoryForCurrentUser.path)
        // Read only: the watch never writes the preference file.
        let store = PreferenceStore(file: PreferenceStore.defaultFile)

        let workspace = NSWorkspace.shared
        // The app's own rule for gaps and for switches no notification told of.
        var foreground = ForegroundWatch(since: Date())
        // Told by notification, and found by looking where none arrived.
        var switches = (notified: 0, polled: 0)
        var schedule = SamplingSchedule()
        let forks = ForkWatcher()
        var events: [String] = []
        let center = workspace.notificationCenter
        func on(_ name: Notification.Name, _ body: @escaping @MainActor () -> Void) -> NSObjectProtocol {
            center.addObserver(forName: name, object: workspace, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            }
        }
        let observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: workspace,
                               queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let key = app.flatMap(ForegroundKey.init) else { return }
                MainActor.assumeIsolated {
                    switches.notified += 1
                    foreground.activate(key, at: Date())
                }
            },
            on(NSWorkspace.willSleepNotification) {
                forks.pause()
                foreground.deactivate(at: Date())
                events.append("Mac uykuya geçiyor.")
            },
            on(NSWorkspace.didWakeNotification) {
                forks.resume()
                events.append("Mac uyandı.")
            }
        ]
        defer {
            observers.forEach(center.removeObserver)
            forks.pause()
        }
        if let key = workspace.frontmostApplication.flatMap(ForegroundKey.init) {
            foreground.activate(key, at: Date())
        }

        var log = WatchLog()
        var readings = 0
        var summaryAt: ContinuousClock.Instant?
        var latest: (ranked: [(target: ScoringTarget, assessment: Assessment)], snapshot: SessionSnapshot,
                     pressure: Pressure?)?
        // The first clock runs through sleep, the second does not.
        let clock = ContinuousClock()
        let awakeClock = SuspendingClock()
        let started = clock.now
        let startedAwake = awakeClock.now
        var ticked = (at: clock.now, awake: awakeClock.now)
        /// Once a tick: what is in front is noted, and what was missed is written and does not count as unused.
        func tick() -> ForegroundKey? {
            let front = workspace.frontmostApplication.flatMap(ForegroundKey.init)
            if let front, front != foreground.history.current { switches.polled += 1 }
            ticked = (clock.now, awakeClock.now)
            if let gap = foreground.tick(front: front, at: Date(), next: watchPeriod, wall: ticked.at,
                                         awake: ticked.awake) {
                events.append(gap.line)
                // In case the wake notification did not arrive.
                forks.resume()
            }
            return front
        }

        func summary() -> [String] {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            let wall = started.duration(to: clock.now).components.seconds
            let awake = startedAwake.duration(to: awakeClock.now).components.seconds
            let footprint = ProcessRecord.counters(getpid()).map { SessionMemory.megabytes($0.footprint) }
            var lines = ["ÖZET: \(wall / 60) dk (uyanık \(awake / 60) dk), \(readings) okuma, ön plan değişimi bildirimle \(switches.notified), "
                + "yoklamayla \(switches.polled); izleyicinin kendi CPU’su "
                + String(format: "%.2f", awake > 0 ? cpu / Double(awake) * 100 : 0)
                + "%, belleği \(footprint ?? "okunamadı")"]
            guard let latest else { return lines }
            lines.append("ÖZET öneriler: " + SuggestionTier.allCases.map { tier in
                "\(tier.title) \(latest.ranked.filter { $0.assessment.tier == tier }.count)"
            }.joined(separator: ", ") + "; bellek baskısı \(latest.pressure.map { "\($0)" } ?? "okunamadı")")
            lines += latest.snapshot.sessions.map {
                "ÖZET oturum PID \($0.id.pid): \($0.state.value.title), \($0.members.count) süreç, "
                    + $0.memory.value.text
            }
            lines.append(WatchLog.totals(latest.snapshot))
            return lines
        }

        try append(["İzleme başladı: \(minutes) dakika (uyku dahil). Hiçbir süreç kapatılmaz. İnceleme satırları yalnız "
            + "\(SessionMemory.megabytes(WatchLog.reviewFloor)) ve üstü için yazılır; Güvenli her zaman yazılır."],
                   to: file)

        let loop = Task { @MainActor in
            while !Task.isCancelled, started.duration(to: clock.now) < .seconds(minutes * 60) {
                let front = tick()
                try autoreleasepool {
                    let pressure = SystemMemory.collect(fallbackPressure: nil).pressure
                    let scan = schedule.closedPanel(at: .now, pressure: pressure)
                    guard scan != .none else { return }
                    let records = ProcessRecord.collect(withCounters: scan == .activity)
                    ProtectionLedger.shared.observe(records)
                    if scan == .activity {
                        ActivityLedger.shared.observe(records.values, present: UserPresence.current())
                    }
                    forks.watch(ForkWatcher.parents(in: records.values))
                    if scan == .activity, schedule.signalsDue(at: .now, pressure: pressure) {
                        SignalLedger.shared.observe(records.values)
                    }
                    engine.observe(records.values)
                    guard scan == .activity else { return }
                    let reports = detectors.observe(records.values)
                    readings += 1
                    // One reading says nothing about activity yet.
                    guard readings > 1 else { return }

                    let running = workspace.runningApplications
                    foreground.keep(Set(running.compactMap(ForegroundKey.init)))
                    let protected = UserDefaults(suiteName: "local.maligunes.Memory")?
                        .dictionary(forKey: "protectedApps") ?? [:]
                    let targets = Scoring.targets(
                        records: records, apps: running.compactMap(WorkspaceApp.init), frontmost: front,
                        held: nil, history: foreground.history, userProtected: Set(protected.keys), sources: sources)
                    let ranked = Scoring.ranked(targets, reports: reports, preferences: store.scoring(),
                                                pressure: pressure)
                    let snapshot = model.snapshot(records)
                    // A Mac that slept during this reading would have counted the sleep: the next tick starts over.
                    if case .slept = WatchGap.between(elapsed: ticked.at.duration(to: clock.now),
                                                      awake: ticked.awake.duration(to: awakeClock.now)) { return }
                    latest = (ranked, snapshot, pressure)

                    var lines = events
                    events = []
                    lines += log.suggestions(ranked) { declaredAppName($0, paths) }
                    lines += log.sessionChanges(snapshot, records: records, status: statusWord,
                                                listening: listening)
                    if summaryAt.map({ $0.duration(to: clock.now) >= .seconds(3_600) }) != false {
                        summaryAt = clock.now
                        lines += summary()
                    }
                    try append(lines, to: file)
                }
                // Counted from the tick, so that the time a reading takes does not delay the next one.
                try? await Task.sleep(until: ticked.at + watchPeriod, tolerance: .seconds(1), clock: clock)
            }
        }
        // Ctrl-C, kill and a closed terminal end the watch with its summary.
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { loop.cancel() }
            source.activate()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        try await loop.value
        // A run that ends while the Mac sleeps still says so.
        _ = tick()
        try append(events + summary() + ["İzleme bitti."], to: file)
    }
}
