import AppKit
import Foundation

private let claudeApp = "/Applications/NoSuchHome/Claude.app/Contents"
private let mainApp = claudeApp + "/MacOS/Claude"
private let disclaimer = claudeApp + "/Helpers/disclaimer"

private func identity(_ pid: pid_t, _ start: UInt64 = 1_000) -> ProcessIdentity {
    ProcessIdentity(pid: pid, uid: getuid(), startSeconds: start, startMicros: 0)
}

private func process(_ pid: pid_t, _ parent: pid_t, _ path: String, start: UInt64 = 1_000,
                     footprint: UInt64? = 100) -> ProcessRecord {
    ProcessRecord(identity: identity(pid, start), parent: parent, flags: 0, path: path,
                  name: (path as NSString).lastPathComponent,
                  counters: footprint.map { ProcessCounters(footprint: $0, cpu: 0, diskRead: 0, diskWrite: 0) })
}

/// A temporary home with session records, and the sources a session model reads.
private final class SessionFixtures {
    let home: String
    let now = SuspendingClock.now
    var infos: [pid_t: ProcessIdentityInfo] = [:]
    var responsible: [pid_t: pid_t] = [:]
    var owners: [pid_t: ProcessIdentity] = [:]
    var level = AccessLevel.standard
    var activity: (ProcessIdentity) -> ProcessActivity? = { _ in nil }

    init() throws {
        let temporary = NSTemporaryDirectory() + "sessions-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
        home = realpath(temporary, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? temporary
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    var cli: String { home + "/Library/Application Support/Claude/claude-code/1.0/claude.app/Contents/MacOS/claude" }

    func folder(_ relative: String) {
        try? FileManager.default.createDirectory(atPath: home + "/" + relative, withIntermediateDirectories: true)
    }

    func session(_ pid: pid_t, cwd: String, title: String = "Başlık", entrypoint: String = "claude-desktop",
                 status: String = "idle", updated: Int = 1_001_000, id: String? = nil, host: String? = nil) {
        folder(".claude/sessions")
        // 00:16:40 is second 1000.
        let object: [String: Any] = ["pid": Int(pid), "procStart": "Thu Jan  1 00:16:40 1970", "startedAt": 1_000_500,
            "kind": "interactive", "entrypoint": entrypoint, "status": status, "statusUpdatedAt": updated,
            "cwd": cwd.hasPrefix("/") ? cwd : home + "/" + cwd, "name": title,
            "sessionId": id ?? "session-\(pid)", "hostSessionId": host ?? "local_host-\(pid)"]
        let data = try? JSONSerialization.data(withJSONObject: object)
        try? data?.write(to: URL(fileURLWithPath: home + "/.claude/sessions/\(pid).json"))
    }

    func remember(_ pid: pid_t, launcher: String, _ owner: pid_t) {
        var info = ProcessIdentityInfo(family: .node, kind: .script, taskName: Claim("iş", .likely))
        info.launcher = Claim(Launcher(name: launcher, pid: owner), .verified)
        infos[pid] = info
    }

    func family(_ pid: pid_t, _ family: ProcessFamily) {
        infos[pid] = ProcessIdentityInfo(family: family, kind: .unknown, taskName: Claim("iş", .likely))
    }

    func model(useResponsible: Bool = true) -> SessionModel {
        var environment = SessionModel.Environment()
        environment.info = { [unowned self] in infos[$0.pid] }
        environment.activity = { [unowned self] in activity($0) }
        environment.responsible = { [unowned self] in useResponsible ? responsible[$0] : nil }
        environment.identity = { [unowned self] in owners[$0] }
        environment.date = { Date(timeIntervalSince1970: 10_000) }
        environment.access = { [unowned self] in level }
        return SessionModel(home: home, environment: environment)
    }

    func inventory(_ list: [ProcessRecord]) -> [pid_t: ProcessRecord] {
        owners = Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0.identity) })
        return Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0) })
    }

    /// Watched for a minute with nothing going on.
    func quiet(_ list: [ProcessRecord]) {
        let ledger = ActivityLedger(hasExited: { _ in false })
        ledger.observe(list, at: now - .seconds(60), present: true)
        ledger.observe(list, at: now, present: true)
        activity = { ledger.activity(for: $0) }
    }
}

private func pids(_ members: [SessionMember]) -> Set<pid_t> { Set(members.map(\.record.identity.pid)) }

extension Verify {
    static func sessionModelTests() throws {
        let f = try SessionFixtures()
        f.folder("alpha/.git")
        f.folder("alpha/.claude/worktrees/w1/.git")
        f.folder("alpha/deep/er")
        f.folder("beta")
        // Two in one folder, one in its worktree, one below it, one elsewhere, one from a terminal.
        f.session(201, cwd: "alpha", title: "Birinci iş", status: "busy")
        f.session(301, cwd: "alpha", title: "İkinci iş")
        f.session(401, cwd: "alpha/.claude/worktrees/w1", title: "Ağaç")
        f.session(501, cwd: "alpha/deep/er", title: "Derin")
        f.session(601, cwd: "beta", title: "Öteki")
        f.session(204, cwd: "beta", title: "İç içe", entrypoint: "sdk-cli")
        let terminal = f.home + "/.local/share/claude/versions/2.0.0"
        let list = [
            process(100, 1, mainApp, footprint: 1_000),
            process(101, 100, claudeApp + "/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"),
            process(102, 100, "/usr/local/bin/node"),
            process(200, 100, disclaimer, footprint: 1), process(201, 200, f.cli, footprint: 2_000),
            process(202, 201, "/bin/zsh", footprint: 3), process(203, 201, "/usr/local/bin/node", footprint: 4),
            process(204, 202, terminal, footprint: 5), process(205, 204, "/usr/bin/true", footprint: 6),
            process(300, 100, disclaimer), process(301, 300, f.cli),
            process(400, 100, disclaimer), process(401, 400, f.cli),
            process(501, 100, f.cli), process(601, 1, f.cli),
            // A claude below a session with no record of its own is part of that session.
            process(302, 301, f.cli),
            // And one directly under the app with none is listed, as uncertain.
            process(700, 100, f.cli),
            // Orphans: held responsible, remembered, ended session, reused PID, the app's own.
            process(800, 1, "/usr/local/bin/node"), process(801, 1, "/usr/local/bin/node"),
            process(802, 1, "/usr/local/bin/node"), process(803, 1, "/usr/local/bin/node", start: 500),
            process(804, 1, "/System/Library/Frameworks/Virtualization.framework/XPCServices/vm"),
            process(805, 804, "/usr/bin/true"),
            process(900, 1, "/usr/bin/other")
        ]
        f.family(203, .mcpServer)
        f.responsible = [800: 201, 804: 100]
        f.remember(801, launcher: "Claude Code", 301)
        f.remember(802, launcher: "Claude Code", 9_999)
        f.remember(803, launcher: "Claude Code", 201)
        let records = f.inventory(list)
        f.quiet(list)
        let snapshot = f.model().snapshot(records, at: f.now)
        func session(_ pid: pid_t) -> SessionEntry { snapshot.sessions.first { $0.id.pid == pid }! }
        try check(Set(snapshot.sessions.map(\.id.pid)) == [201, 204, 301, 401, 501, 601, 700],
                  "one session per recorded claude, and one uncertain for an unrecorded one under the app")
        try check(pids(session(201).members) == [200, 201, 202, 203]
                    && pids(session(204).members) == [204, 205]
                    && pids(session(301).members) == [300, 301, 302],
                  "trees carry the wrapper and children only; a nested session is its own")
        try check(session(201).members.first?.record.identity.pid == 201
                    && session(201).memory.confidence == .verified && session(700).memory.confidence == .likely,
                  "the session comes first, and an unrecorded one is less sure of its memory")
        // A daemon that others may use outlives the session macOS names for it, so it is not counted in it.
        let loose = snapshot.detached(from: identity(201)) + snapshot.detached(from: identity(301))
        try check(pids(loose) == [800, 801] && loose.map(\.link) == [.responsible, .remembered]
                    && loose.allSatisfy { $0.link.confidence == .likely },
                  "an orphan is detached, with the session it came from where that can be told")
        try check(pids(snapshot.shared) == [100, 101, 102, 804, 805]
                    && pids(snapshot.detached) == [800, 801, 802, 803]
                    && snapshot.detached.filter { $0.session == nil }.map(\.record.identity.pid).sorted() == [802, 803],
                  "the app and its services are shared; an ended or reused launcher leaves no session named")
        try check(session(201).memory.value.ceiling == 2_000 + 1 + 3 + 4
                    && snapshot.totalMemory.measured == list.filter { $0.identity.pid != 900 }
                        .reduce(0) { $0 + ($1.counters?.footprint ?? 0) },
                  "each session sums its own, and nothing is counted twice")

        let without = f.model(useResponsible: false).snapshot(records, at: f.now)
        let lost = pids(snapshot.allMembers).subtracting(pids(without.allMembers))
        try check(lost == [800, 804, 805],
                  "without the responsible-process call only the orphans nothing remembers drop out")

        let groups = snapshot.groups
        try check(groups.map { $0.project?.name } == ["alpha", "beta", nil]
                    && Set(groups[0].sessions.map(\.id.pid)) == [201, 301, 401, 501]
                    && Set(groups[1].sessions.map(\.id.pid)) == [204, 601],
                  "sessions group by the project of their folder, worktrees and subfolders with their root")
        let same = groups[0].sessions.filter { [201, 301].contains($0.id.pid) }
        try check(same.count == 2 && Set(same.map(\.id)).count == 2 && Set(same.compactMap(\.title)) == ["Birinci iş", "İkinci iş"]
                    && Set(same.compactMap(\.sessionID)).count == 2 && Set(same.compactMap(\.hostID)).count == 2
                    && same.map(\.state.value) != [] && pids(same[0].members).isDisjoint(with: pids(same[1].members)),
                  "two sessions in one folder stay apart by PID, title, identifiers and processes")
        try check(session(201).project.confidence == .verified && session(601).project.confidence == .likely,
                  "a marked root is verified, a bare folder only likely")
        try check(session(201).origin.value == .desktop && session(204).origin.value == .terminal
                    && session(204).state.value == .unknown,
                  "a terminal session is labelled and its state is not judged")
        try check(session(700).identification.confidence == .unknown && session(700).title == nil
                    && session(700).state.value == .unknown && session(700).project.value == nil
                    && session(700).origin.value == .desktop && session(700).origin.confidence == .likely,
                  "an unrecorded claude is uncertain in every answer")
        try check(session(201).state.value == .active && session(301).state.value == .idle
                    && session(201).identification.confidence == .verified,
                  "a busy record with a shell is active; a long quiet one is idle")

        f.session(301, cwd: "alpha", id: "session-201")
        let doubled = f.model().snapshot(records, at: f.now).sessions.filter { [201, 301].contains($0.id.pid) }
        try check(doubled.count == 2 && doubled.allSatisfy { $0.identification.confidence == .likely },
                  "one identifier in two processes is only likely")
    }

    /// Random forests with sessions, the app, orphans and ties in them.
    static func sessionPartitionTests() throws {
        let f = try SessionFixtures()
        var state: UInt64 = 42
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        let paths = [f.cli, disclaimer, "/bin/zsh", "/usr/local/bin/node", mainApp, "/usr/bin/other"]
        var sound = true, counted = 0
        for round in 0..<150 {
            f.responsible = [:]
            f.infos = [:]
            var list: [ProcessRecord] = []
            for index in 0..<30 {
                let pid = pid_t(1_000 + round * 40 + index)
                let parent = index == 0 || next(4) == 0 ? 1 : list[next(list.count)].identity.pid
                list.append(process(pid, parent, paths[next(paths.count)], start: 1_000 + UInt64(next(3)),
                                    footprint: next(9) == 0 ? nil : UInt64(next(1_000))))
                if next(5) == 0 { f.responsible[pid] = pid_t(1_000 + round * 40 + next(30)) }
                if next(6) == 0 { f.remember(pid, launcher: "Claude Code", pid_t(1_000 + round * 40 + next(40))) }
            }
            let records = f.inventory(list)
            let snapshot = f.model().snapshot(records, at: f.now)
            let members = snapshot.allMembers.map(\.record.identity.pid)
            let placed = Set(members)
            // Claude's own: every claude, the app and all their descendants.
            let owed = Set(list.filter { record in
                ([record] + record.lineage(in: records)).contains { $0.path == f.cli || $0.path == mainApp }
            }.map(\.identity.pid))
            let parts = snapshot.sessions.map(\.memory.value) + [snapshot.sharedMemory, snapshot.detachedMemory]
            sound = sound && members.count == placed.count && owed.isSubset(of: placed)
                && parts.reduce(0) { $0 + $1.measured } == snapshot.totalMemory.measured
                && parts.reduce(0) { $0 + $1.count } == members.count
                && snapshot.sessions.allSatisfy { !$0.members.isEmpty && $0.members.first?.record.identity == $0.id }
            counted += members.count
        }
        try check(sound && counted > 2_000,
                  "over random trees every process of Claude's is counted exactly once and the parts add up")

        let holes = SessionMemory([1_048_576, nil, 1])
        try check(holes.ceiling == nil && holes.measured == 1_048_577 && holes.unmeasured == 1
                    && holes.text.contains("ölçülemeyen 1") && !holes.text.contains("en fazla"),
                  "an unmeasured process leaves no ceiling")
        try check(SessionMemory([1_048_576, 1]).text == "yaklaşık, en fazla 2 MB"
                    && SessionMemory([UInt64.max, 1]).ceiling == nil,
                  "a ceiling is rounded up, and an overflow gives none")
    }

    static func sessionStateTests() throws {
        let started = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 10_000)
        func quiet(_ waited: Double?, _ status: ClaudeState.Status = .idle) -> SessionStateEvidence {
            var evidence = SessionStateEvidence(startedAt: started)
            evidence.status = ClaudeState(status: status, since: waited.map { now - $0 })
            evidence.load = .quiet
            return evidence
        }
        func state(_ evidence: SessionStateEvidence) -> SessionState { SessionModel.state(evidence, at: now).value }
        try check(state(quiet(1_800)) == .idle && state(quiet(1_799.9)) == .waiting && state(quiet(0)) == .waiting,
                  "idle starts at thirty minutes of waiting")
        try check(state(quiet(nil)) == .waiting && state(quiet(-5)) == .waiting && state(quiet(9_100)) == .waiting,
                  "an unknown, future or pre-start wait is never idle")
        var evidence = quiet(3_600)
        evidence.lastActivity = 1_799
        try check(state(evidence) == .waiting, "activity within the half hour keeps it from idle")
        evidence.lastActivity = 1_800
        try check(state(evidence) == .idle, "older activity does not")
        evidence.load = .unobserved
        try check(state(evidence) == .unknown, "unobserved processes are unknown, not idle")
        evidence.load = .busy
        try check(state(evidence) == .active, "activity is active whatever the record says")
        evidence = quiet(3_600)
        evidence.commandOpen = true
        let hanging = SessionModel.state(evidence, at: now)
        evidence.load = .busy
        try check(hanging.value == .active && hanging.confidence == .likely
                    && SessionModel.state(evidence, at: now).confidence == .verified
                    && state(quiet(3_600, .busy)) == .active,
                  "an open command or a busy record is active, surely so only with activity")
        evidence = quiet(3_600)
        evidence.status = nil
        var unrecorded = quiet(3_600)
        unrecorded.recorded = false
        var terminal = quiet(3_600)
        terminal.origin = .terminal
        try check([evidence, unrecorded, terminal].allSatisfy { state($0) == .unknown },
                  "no status word, no record or a terminal session is unknown")

        // Readings that stopped long ago say nothing.
        let f = try SessionFixtures()
        f.session(201, cwd: "nowhere")
        let list = [process(201, 1, f.cli)]
        let records = f.inventory(list)
        f.quiet(list)
        try check(f.model().snapshot(records, at: f.now).sessions[0].state.value == .idle
                    && f.model().snapshot(records, at: f.now + .seconds(151)).sessions[0].state.value == .unknown,
                  "stale activity readings turn idle into unknown")
        f.session(201, cwd: "nowhere", status: "waiting-for-permission")
        try check(f.model().snapshot(records, at: f.now).sessions[0].state.value == .unknown,
                  "a status word that is not known is unknown")

        // A shell that only starts a server is not a command.
        f.session(201, cwd: "nowhere")
        let server = list + [process(202, 201, "/bin/zsh"), process(203, 202, "/usr/local/bin/node")]
        f.family(203, .mcpServer)
        let served = f.inventory(server)
        f.quiet(server)
        try check(f.model().snapshot(served, at: f.now).sessions[0].state.value == .idle,
                  "a server's wrapper shell does not make a session active")
        f.infos = [:]
        try check(f.model().snapshot(served, at: f.now).sessions[0].state.value == .active,
                  "a shell that is no server's does")
    }

    static func sessionPrivacyTests() throws {
        let f = try SessionFixtures()
        let secret = "sk-proj-Zk3mPq9LtV7wXy2aBc4dEf6g"
        f.folder("Documents/gizli-musteri/.git")
        f.folder("acik/.git")
        f.folder(secret + "/.git")
        f.session(201, cwd: "Documents/gizli-musteri", title: "Özel başlık\nikinci satır", id: "raw-session-id",
                  host: "local_raw-host-id")
        f.session(301, cwd: "Documents/gizli-musteri/.claude/worktrees/x")
        f.session(401, cwd: secret)
        f.session(501, cwd: "acik/../Documents/gizli-musteri")
        f.session(601, cwd: "/")
        let list = [201, 301, 401, 501, 601].map { process($0, 1, f.cli) }
        let records = f.inventory(list)
        let model = f.model()
        var snapshot = model.snapshot(records, at: f.now)
        func project(_ pid: pid_t) -> SessionClaim<SessionProject?>? {
            snapshot.sessions.first { $0.id.pid == pid }?.project
        }
        func dumped() -> String {
            var text = ""
            dump(snapshot, to: &text)
            return text
        }
        try check(project(201)?.value?.name == nil && project(201)?.value?.basis == .protected
                    && project(201)?.value?.key == project(301)?.value?.key && snapshot.groups.count >= 2,
                  "without the permission a protected project is grouped but not named")
        try check(project(401)?.value?.name == nil && project(501)?.value == nil && project(601)?.value == nil,
                  "a secret-like, indirect or rootless folder is not named")
        try check(snapshot.sessions.first?.title == "Özel başlıkikinci satır",
                  "the title is kept as one line")
        let text = dumped()
        try check(!["gizli-musteri", "raw-session-id", "raw-host-id", f.home + "/Documents", secret]
            .contains(where: text.contains), "no folder path, protected name or raw identifier is in a snapshot")
        let report = sessionReport(snapshot)
        try check(!report.contains { $0.contains("Özel") || $0.contains("Başlık") || $0.contains("gizli")
                    || $0.contains(f.home) || $0.contains(secret) },
                  "the dump has no title, folder path or protected name")
        f.level = .fullDisk
        snapshot = model.snapshot(records, at: f.now)
        try check(project(201)?.value?.name == "gizli-musteri" && project(301)?.value?.name == "gizli-musteri",
                  "with the permission it is named, on the same model")
        f.level = .standard
        snapshot = model.snapshot(records, at: f.now)
        try check(project(201)?.value?.name == nil, "and no longer once the permission is taken away")
    }

    static func sessionDetailTests() throws {
        let detail = ProcessDetailText(pid: 42, name: "claude\nPID: 1", user: "kullanici", parentPID: 7,
                                       parentName: "disclaimer", cpuTime: 3_723_459_999_999,
                                       footprint: 1_048_577, started: Date(timeIntervalSince1970: 0))
        try check(detail.text(timeZone: TimeZone(secondsFromGMT: 0)!) == """
            PID: 42
            Süreç adı: claudePID: 1
            Kullanıcı: kullanici
            Üst süreç PID: 7
            Üst süreç adı: disclaimer
            CPU süresi: 1:02:03,45
            Bellek: yaklaşık 2 MB
            Başlangıç: 1970-01-01 00:00:00 +0000
            """, "the copied details are complete, one per line, rounded down in time and up in memory")
        let empty = ProcessDetailText(pid: 9).text()
        try check(empty.components(separatedBy: "okunamadı").count == 8, "what was not read says so")
        let member = SessionMember(record: process(5, 1, "/bin/zsh"), depth: 0, family: .shell, link: .tree,
                                   parentName: "launchd")
        try check(ProcessDetailText(member, user: "u").text().contains("Süreç adı: zsh")
                    && ProcessDetailText(member, user: "u").parentName == "launchd",
                  "a member gives its own details")

        let listed = identity(77)
        try check(PIDCheck.of(listed, current: { _ in listed }) == .same
                    && PIDCheck.of(listed, current: { _ in identity(77, 2_000) }) == .reused
                    && PIDCheck.of(listed, current: { _ in nil }, hasExited: { _ in true }) == .gone
                    && PIDCheck.of(listed, current: { _ in nil }, hasExited: { _ in false }) == .unverifiable,
                  "a PID is the same process only when its identity still matches")
        let own = ProcessRecord.read(getpid())!.identity
        try check(PIDCheck.of(own) == .same
                    && PIDCheck.of(ProcessIdentity(pid: own.pid, uid: own.uid, startSeconds: own.startSeconds - 1,
                                                   startMicros: own.startMicros)) == .reused,
                  "the live check tells an earlier holder of a PID apart")
    }

    static func desktopSessionGuardTests() throws {
        let support = "/Users/x/Library/Application Support/Claude/claude-code/1/claude.app/Contents/MacOS/claude"
        let terminal = "/Users/x/.local/share/claude/versions/2.0.0"
        let list = [
            process(100, 1, mainApp), process(200, 100, disclaimer), process(201, 200, support),
            process(202, 201, "/bin/zsh"), process(203, 201, "/usr/local/bin/node"), process(204, 202, terminal),
            process(300, 100, disclaimer), process(301, 300, "/opt/x/claude"),
            process(400, 1, terminal), process(401, 1, "/opt/homebrew/bin/claude"), process(500, 1, support),
            process(501, 1, support), process(600, 1, "/usr/local/bin/node"), process(700, 100, disclaimer),
            process(701, 700, "/usr/local/bin/node"), process(800, 1, "/opt/homebrew/bin/claude")
        ]
        let records = Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0) })
        let desktop = ClaudeSession(interactive: true, fromDesktopApp: true)
        let other = ClaudeSession(interactive: true, fromDesktopApp: false)
        let known: [pid_t: ClaudeSession] = [204: desktop, 301: other, 400: other, 501: other, 600: desktop,
                                             800: desktop]
        let ledger = ProtectionLedger(responsible: { _ in nil })
        let protection = ProcessProtections(records: records, apps: [], userProtected: [], ledger: ledger,
                                            sessions: { known[$0.pid] })
        let held = Set(list.filter { protection.reason(for: $0) == DesktopSessionGuard.reason }.map(\.identity.pid))
        try check(held == [100, 200, 201, 204, 300, 301, 400, 401, 500, 501, 600, 700, 800],
                  "a possible Desktop session's process and every wrapper of the app are held")
        try check([202, 203, 701].allSatisfy { protection.reason(for: records[$0]!) == nil },
                  "what a session started outside the app's bundle is judged as before")
        try check([400, 501].allSatisfy { protection.reason(for: records[$0]!) == DesktopSessionGuard.reason },
                  "a record with another entrypoint excuses nothing")

        // Both routes ask this: signals through ProcessProtections, the app route directly.
        func blocked(_ pid: pid_t, among others: [ProcessRecord], _ found: ClaudeSession? = nil) -> Bool {
            let inventory = Dictionary(uniqueKeysWithValues: others.map { ($0.identity.pid, $0) })
            let direct = DesktopSessionGuard.holds(inventory[pid]!, in: inventory, session: { _ in found })
            let signal = ProcessProtections(records: inventory, apps: [], userProtected: [], ledger: ledger,
                                            sessions: { _ in found }).reason(for: inventory[pid]!)
            return direct && signal == DesktopSessionGuard.reason
        }
        try check([200, 201, 301, 401, 500, 800].allSatisfy { blocked($0, among: [records[$0]!]) },
                  "with no record and nothing else in the inventory they are still held")
        let bundled = process(510, 1, "/Users/x/Library/Application Support/Claude/claude-code-fixed/a/"
                              + "claude.app/Contents/MacOS/claude")
        try check(blocked(510, among: [bundled]), "Claude Code's own app bundle is held on either route")
        try check(![202, 203, 701].contains { blocked($0, among: [records[$0]!]) },
                  "a shell or a server left alone in the inventory is not taken for a session")
        // Nested: the app above it, or a Desktop record, comes before "a session started it".
        let nested = [200, 201, 202, 204].map { records[$0]! }
        try check([nil, other, desktop].allSatisfy { blocked(204, among: nested, $0) }
                    && blocked(204, among: Array(nested.dropFirst())),
                  "a Claude Code inside a Desktop session is held, whatever its record and with a gap above")
        let outside = [process(960, 1, "/opt/x/claude"), process(961, 960, "/bin/zsh"),
                       process(962, 961, "/opt/x/claude")]
        try check(blocked(962, among: outside, desktop) && !blocked(962, among: outside),
                  "elsewhere one that a session started is held by a Desktop record only")

        func on(_ record: ProcessRecord, _ device: UInt32, foreground: Bool? = true) -> ProcessRecord {
            var record = record
            record.terminal = .attached(device: device, foreground: foreground)
            return record
        }
        let shell = on(process(900, 1, "/bin/zsh"), 5, foreground: false)
        let run = on(process(901, 900, "/opt/homebrew/bin/claude"), 5)
        let script = on(process(904, 900, "/bin/sh"), 5)
        let scripted = on(process(905, 904, "/opt/homebrew/bin/claude"), 5)
        try check(!blocked(901, among: [shell, run]) && !blocked(905, among: [shell, script, scripted]),
                  "a terminal's foreground job under an interactive shell on it is a terminal session")
        let programs = ["/opt/homebrew/bin/tmux", "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
                        "/opt/x/iterm2"]
        try check(programs.allSatisfy { path in
            blocked(901, among: [on(process(900, 1, path), 5, foreground: false), run])
                && blocked(901, among: [process(900, 1, path), run])
        }, "a terminal program's name above it proves nothing")
        var detached = run
        detached.terminal = .detached
        try check(blocked(901, among: [shell, detached]) && blocked(901, among: [run])
                    && blocked(901, among: [on(shell, 7, foreground: false), run])
                    && blocked(901, among: [on(shell, 5), run]),
                  "no terminal, no shell, another terminal or a shell without job control proves nothing")
        try check(blocked(901, among: [shell, on(run, 5, foreground: false)])
                    && blocked(901, among: [shell, on(run, 5, foreground: nil)]),
                  "a job that does not hold the terminal proves nothing")
        try check(blocked(905, among: [shell, scripted]), "a missing link to the shell proves nothing")
        try check(blocked(901, among: [detached], other) && !blocked(901, among: [shell, run], other),
                  "another entrypoint neither frees a process nor takes the terminal's proof away")
        let own = [support,
                   "/Users/x/Library/Application Support/Claude/claude-code-fixed/a/claude.app/Contents/MacOS/claude",
                   "/Applications/Claude.app/Contents/Helpers/claude"]
        try check(own.allSatisfy { path in
            let inTerminal = [shell, on(process(901, 900, path), 5)]
            return blocked(901, among: inTerminal) && blocked(901, among: inTerminal, other)
        }, "the app's own executable is held even as a terminal's foreground job")
        try check(blocked(901, among: [shell, run], desktop), "a Desktop record outweighs a terminal")

        let stray = process(950, 949, "/opt/x/disclaimer")
        try check([nil, other].allSatisfy { blocked(950, among: [stray], $0) },
                  "a wrapper is held wherever it is, with nothing above or below it")

        // The application itself, on both routes.
        let inside = ["/MacOS/Claude", "/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
                      "/Helpers/chrome-native-host"].enumerated().map {
            process(pid_t(970 + $0.offset), 1, claudeApp + $0.element)
        }
        try check(inside.allSatisfy { blocked($0.identity.pid, among: [$0]) && blocked($0.identity.pid, among: inside) },
                  "no process of the application's bundle takes a signal, whatever it is called")
        try check(blocked(100, among: list, desktop) && blocked(100, among: list, other),
                  "nor does its main process, with everything it runs in the inventory")
        let bundle = String(claudeApp.dropLast("/Contents".count))
        func identified(_ id: String, _ path: String) -> AppIdentity {
            AppIdentity(process: identity(100), bundleID: id, bundlePath: path,
                        executablePath: path + "/Contents/MacOS/Claude", launchDate: Date())
        }
        func refusal(_ app: AppIdentity, _ force: Bool, _ confirmed: Bool, held: Bool = true) -> String? {
            DesktopSessionGuard.appRefusal(app, held: held, force: force, riskConfirmed: confirmed,
                                           allowed: true)
        }
        let apps = [identified("com.anthropic.claudefordesktop", bundle), identified("other", bundle),
                    identified("com.anthropic.claudefordesktop", "/Users/x/Moved.app")]
        try check(!DesktopSessionGuard.allowsApplicationQuit && apps.allSatisfy { app in
            [(false, true), (false, false), (true, true), (true, false)].allSatisfy { force, confirmed in
                DesktopSessionGuard.appRefusal(app, held: false, force: force, riskConfirmed: confirmed)
                    == DesktopSessionGuard.applicationQuitClosed
            }
        }, "in this build the engine refuses to quit the Claude application, confirmed or not")
        try check(apps.allSatisfy { refusal($0, false, true) == nil },
                  "the Claude application may be asked to quit once that is confirmed")
        try check(apps.allSatisfy {
            refusal($0, false, false) != nil && refusal($0, true, true) != nil && refusal($0, true, false) != nil
        }, "never without a confirmation, and never by force")
        let helper = identified("com.anthropic.claudefordesktop.helper",
                                bundle + "/Contents/Frameworks/Claude Helper.app")
        try check(refusal(helper, false, true) == DesktopSessionGuard.reason
                    && refusal(identified("x", "/Applications/x.app"), false, true, held: false) == nil,
                  "anything else the guard holds is not quit by the app route, and other apps are unchanged")
        let target = QuitTarget(route: .application(apps[0]), name: "Claude")
        try check(target.isClaudeApp, "the interface can tell that no force quit is to be offered")
        for count in [0, 2] {
            let text = SessionSnapshot.quitWarning(activeSessions: count).joined(separator: " ")
            try check(text.contains("Bütün Claude oturumları") && !text.contains("yok")
                        && text.contains(count == 0 ? "aktif görev olabilir" : "en az 2 oturumda aktif görev"),
                      "the confirmation warns about every session, with \(count) seen at work")
        }

        try check(DesktopSessionGuard.reason.contains("Claude’da arşivleyin ya da Etkinlik Monitörü’nü kullanın"),
                  "the reason says what to do instead")

        var sources = TaskDetectors.Environment()
        sources.info = { _ in nil }
        sources.activity = { _ in nil }
        sources.signals = { _ in nil }
        sources.responsible = { _ in nil }
        let targets = Scoring.targets(records: records, apps: [], frontmost: nil, held: nil, history: nil,
                                      userProtected: [], ledger: ledger, sources: sources)
        func holdsTarget(_ pid: pid_t, _ targets: [ScoringTarget]) -> Bool {
            targets.first { $0.members.first?.identity.pid == pid }?.protection?
                .hasSuffix(DesktopSessionGuard.reason) == true
        }
        try check([100, 200, 201].allSatisfy { holdsTarget($0, targets) },
                  "a tree or group that would take a Desktop session with it is held as well")
        for pid: pid_t in [200, 401, 500] {
            let alone = Scoring.targets(records: [pid: records[pid]!], apps: [], frontmost: nil, held: nil,
                                        history: nil, userProtected: [], ledger: ledger, sources: sources)
            try check(holdsTarget(pid, alone), "and so is the group of a lone PID \(pid)")
        }
    }

    /// The signal route itself, on a stand-in: a copy of this test program placed where the Desktop
    /// app keeps Claude Code, detached so that no real session is above it. It leaves by itself.
    static func desktopSessionSignalTests() async throws {
        let f = try SessionFixtures()
        func standIn(_ relative: String, named: String = "claude") async throws -> ProcessTarget {
            let path = f.home + "/" + relative
            f.folder((relative as NSString).deletingLastPathComponent)
            try FileManager.default.copyItem(atPath: Bundle.main.executablePath!, toPath: path)
            let shell = Process()
            let pipe = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "\"$0\" --idle </dev/null >/dev/null 2>&1 & echo $!", path]
            shell.standardOutput = pipe
            try shell.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            guard let pid = pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw VerificationFailure(description: "stand-in did not yield a PID")
            }
            for _ in 0..<30 {
                if let record = ProcessRecord.read(pid), record.parent == 1, record.executableName == named,
                   let target = ProcessTarget.capture(record) { return target }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw VerificationFailure(description: "stand-in was not eligible for signaling")
        }
        // None has a record or a terminal: where the app keeps Claude Code, elsewhere, and in the
        // place of the application's own main process.
        for (place, name) in [("Library/Application Support/Claude/claude-code/1/claude", "claude"),
                              (".local/share/claude/bin/claude", "claude"),
                              ("Claude.app/Contents/MacOS/Claude", "Claude")] {
            let held = try await standIn(place, named: name)
            let quit = await held.request()
            let forced = await held.request(force: true)
            try check(quit == .blocked(DesktopSessionGuard.reason) && forced == .blocked(DesktopSessionGuard.reason)
                        && ProcessRecord.read(held.process.pid)?.identity == held.process,
                      "neither quit nor force quit signals it: \(place)")
        }
    }

    /// Everything the dump prints. No title, argument or path: a project is named by its folder only
    /// where that may be shown, a process by its family and PID.
    static func sessionReport(_ snapshot: SessionSnapshot) -> [String] {
        func count(_ origin: SessionOrigin) -> Int { snapshot.sessions.filter { $0.origin.value == origin }.count }
        let groups = snapshot.groups
        var lines = [
            "Oturum dökümü (gölge): hiçbir süreç veya oturum değiştirilmez.",
            "Oturum: \(snapshot.sessions.count) (Claude Desktop \(count(.desktop)), Terminal/CLI \(count(.terminal)), "
                + "belirsiz kaynak \(count(.unknown))), proje grubu: \(groups.count)",
            "Kayıtlı: \(snapshot.sessions.filter(\.identification.value).count), başlığı okunan: "
                + "\(snapshot.sessions.filter { $0.title != nil }.count)",
            "Durum: " + SessionState.allCases.map { state in
                "\(state.title) \(snapshot.sessions.filter { $0.state.value == state }.count)"
            }.joined(separator: ", ")
        ]
        func tree(_ members: [SessionMember]) -> [String] {
            members.map { member in
                let memory = member.footprint.map(SessionMemory.megabytes) ?? "bellek okunamadı"
                let link = (member.link == .tree ? "" : " [\(member.link)]")
                + (member.session.map { " (PID \($0.pid) oturumundan)" } ?? "")
                return String(repeating: "  ", count: member.depth + 2)
                    + "PID \(member.record.identity.pid) \(member.family.rawValue) \(memory)\(link)"
            }
        }
        for group in groups {
            lines.append("\nProje: \(group.project.map { $0.name ?? "(adı gösterilmiyor)" } ?? "(bilinmiyor)")")
            for session in group.sessions {
                lines.append("  Oturum PID \(session.id.pid) · \(session.origin.value.title) · kimlik "
                    + "\(session.identification.confidence.sessionLabel) · proje \(session.project.confidence.sessionLabel)")
                lines.append("    durum \(session.state.value.title) (\(session.state.confidence.sessionLabel)): "
                    + session.state.reason)
                lines.append("    \(session.members.count) süreç, \(session.memory.value.text) "
                    + "(\(session.memory.confidence.sessionLabel))")
                lines += tree(session.members)
            }
        }
        lines.append("\nOrtak Claude: \(snapshot.shared.count) süreç, \(snapshot.sharedMemory.text)")
        lines += tree(snapshot.shared)
        lines.append("\nOturumdan kopmuş: \(snapshot.detached.count) süreç, \(snapshot.detachedMemory.text)")
        lines += tree(snapshot.detached)
        let members = snapshot.allMembers.map(\.record.identity.pid)
        let parts = snapshot.sessions.map(\.memory.value.measured).reduce(0, +)
        lines.append("\nToplam: \(members.count) süreç, \(snapshot.totalMemory.text)")
        lines.append("Oturumlar \(SessionMemory.megabytes(parts)), ortak "
            + "\(SessionMemory.megabytes(snapshot.sharedMemory.measured)), kopmuş "
            + SessionMemory.megabytes(snapshot.detachedMemory.measured))
        lines.append("Tek sayım: \(members.count == Set(members).count ? "evet" : "HAYIR"), bölümler toplamı tutuyor: "
            + (parts + snapshot.sharedMemory.measured + snapshot.detachedMemory.measured
                == snapshot.totalMemory.measured ? "evet" : "HAYIR"))
        return lines
    }

    /// Shadow mode: this Mac's sessions after a minute of watching. Nothing is closed.
    static func sessionDump() async throws {
        var identification = IdentityEngine.Environment()
        identification.access = { .standard }
        let engine = IdentityEngine(environment: identification)
        var environment = SessionModel.Environment()
        environment.info = { engine.info(for: $0) }
        environment.access = { .standard }
        var records: [pid_t: ProcessRecord] = [:]
        for round in 0..<2 {
            if round > 0 { try await Task.sleep(for: .seconds(61)) }
            records = ProcessRecord.collect()
            ActivityLedger.shared.observe(records.values, present: UserPresence.current())
            engine.observe(records.values)
        }
        let model = SessionModel(environment: environment)
        var snapshot: SessionSnapshot?
        let cost = ContinuousClock().measure { snapshot = model.snapshot(records) }
        guard let snapshot else { return }
        sessionReport(snapshot).forEach { print($0) }
        environment.responsible = { _ in nil }
        let without = SessionModel(environment: environment).snapshot(records)
        let found = Set(without.allMembers.map(\.record.identity.pid))
        let added = snapshot.allMembers.filter { !found.contains($0.record.identity.pid) }.count
        let byCall = snapshot.allMembers.filter { $0.link == .responsible }.count
        print("Sorumlu süreç çağrısı olmadan listeden düşen: \(added); onunla bağlanan: \(byCall)")
        print("COST snapshot=\(cost) processes=\(records.count)")
    }
}
