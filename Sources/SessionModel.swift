import Darwin
import Foundation

// Local Claude Code sessions: which there are, where they work, what runs under each and what that
// holds. Engine only, computed when asked for from an inventory and the ledgers already kept:
// nothing here feeds the interface, recommendations, protection or termination, nothing is signalled
// and nothing is written anywhere.

enum SessionState: CaseIterable {
    case active, waiting, idle, unknown

    var title: String {
        switch self {
        case .active: "aktif"
        case .waiting: "bekleyen"
        case .idle: "boşta"
        case .unknown: "belirsiz"
        }
    }
}

enum SessionOrigin {
    case desktop, terminal, unknown

    var title: String {
        switch self {
        case .desktop: "Claude Desktop"
        case .terminal: "Terminal/CLI"
        case .unknown: "kaynağı belirsiz"
        }
    }
}

extension Confidence {
    /// The words used for sessions.
    var sessionLabel: String {
        switch self {
        case .unknown: "Belirsiz"
        case .likely: "Olası"
        case .verified: "Doğrulandı"
        }
    }
}

/// One answer about a session, with how sure it is and why.
struct SessionClaim<Value> {
    let value: Value
    let confidence: Confidence
    let reason: String

    init(_ value: Value, _ confidence: Confidence, _ reason: String) {
        self.value = value
        self.confidence = confidence
        self.reason = reason
    }
}

/// How a process was tied to the place it is counted in.
enum SessionLink {
    /// Parent chain, the session's launch wrapper, macOS's responsible process, a parent seen
    /// earlier, or the place the executable is in.
    case tree, wrapper, responsible, remembered, bundle

    var confidence: Confidence {
        switch self {
        case .tree, .wrapper, .bundle: .verified
        case .responsible, .remembered: .likely
        }
    }
}

struct SessionMember {
    let record: ProcessRecord
    /// Within its own bucket.
    let depth: Int
    let family: ProcessFamily
    let link: SessionLink
    let parentName: String?
    /// For a detached process, the listed session it came from, where that can be told.
    var session: ProcessIdentity? = nil

    var footprint: UInt64? { record.counters?.footprint }
}

/// What a set of processes holds. The sum of footprints is at most what they could free, so it is
/// only given as that when every one of them was measured.
struct SessionMemory: Equatable {
    private(set) var count = 0
    private(set) var unmeasured = 0
    /// Bytes of the measured ones.
    private(set) var measured: UInt64 = 0

    init(_ footprints: some Sequence<UInt64?>) {
        for footprint in footprints {
            count += 1
            let (sum, overflow) = measured.addingReportingOverflow(footprint ?? 0)
            if footprint == nil || overflow { unmeasured += 1 } else { measured = sum }
        }
    }

    var ceiling: UInt64? { unmeasured == 0 ? measured : nil }

    /// Rounded up, so that a stated ceiling never falls below the sum.
    static func megabytes(_ bytes: UInt64) -> String {
        "\(bytes / 1_048_576 + (bytes % 1_048_576 == 0 ? 0 : 1)) MB"
    }

    var text: String {
        ceiling.map { "yaklaşık, en fazla " + Self.megabytes($0) }
            ?? "ölçülemeyen \(unmeasured) süreç var; ölçülenler yaklaşık " + Self.megabytes(measured)
    }
}

struct SessionEntry: Identifiable {
    /// The session's own process.
    let id: ProcessIdentity
    /// As in Claude's sidebar. Memory only: to be shown, never written, logged or dumped.
    let title: String?
    let origin: SessionClaim<SessionOrigin>
    /// Whether a validated session record says this is a session.
    let identification: SessionClaim<Bool>
    /// nil: no record.
    let interactive: Bool?
    /// Digests of the record's identifiers.
    let sessionID: Opaque?
    let hostID: Opaque?
    let project: SessionClaim<SessionProject?>
    /// The session's process first.
    let members: [SessionMember]
    let memory: SessionClaim<SessionMemory>
    let state: SessionClaim<SessionState>
}

struct SessionGroup {
    /// nil for sessions whose folder is not known.
    let project: SessionProject?
    var sessions: [SessionEntry]
}

/// Every process of Claude's is in exactly one of a session, `shared` and `detached`. A session holds
/// only what is under it by parent links: ending it need not end anything else.
struct SessionSnapshot {
    let sessions: [SessionEntry]
    /// Claude Desktop itself and what it runs for all sessions.
    let shared: [SessionMember]
    /// Started under a session and no longer under it: its parent exited, or the session did.
    let detached: [SessionMember]

    func detached(from session: ProcessIdentity) -> [SessionMember] { detached.filter { $0.session == session } }

    /// Sessions quitting the Claude application would interrupt, as far as they are seen at work.
    var activeDesktopSessions: Int {
        sessions.filter { $0.origin.value != .terminal && $0.state.value == .active }.count
    }

    /// What the confirmation for quitting the application says. Never that there is no task:
    /// a session not seen at work may still have one.
    static func quitWarning(activeSessions: Int) -> [String] {
        ["Bütün Claude oturumları kapanacak veya etkilenecek.",
         activeSessions > 0 ? "Uyarı: en az \(activeSessions) oturumda aktif görev görünüyor."
            : "Uyarı: aktif görev olabilir."]
    }

    var sharedMemory: SessionMemory { SessionMemory(shared.map(\.footprint)) }
    var detachedMemory: SessionMemory { SessionMemory(detached.map(\.footprint)) }
    var allMembers: [SessionMember] { sessions.flatMap(\.members) + shared + detached }
    var totalMemory: SessionMemory { SessionMemory(allMembers.map(\.footprint)) }

    /// Sessions by project, named projects first and in name order.
    var groups: [SessionGroup] {
        var groups: [SessionGroup] = []
        var index: [Opaque: Int] = [:]
        var unplaced: [SessionEntry] = []
        for session in sessions {
            guard let project = session.project.value else {
                unplaced.append(session)
                continue
            }
            if let found = index[project.key] {
                groups[found].sessions.append(session)
            } else {
                index[project.key] = groups.count
                groups.append(SessionGroup(project: project, sessions: [session]))
            }
        }
        groups.sort {
            switch ($0.project?.name, $1.project?.name) {
            case let (a?, b?): a.localizedStandardCompare(b) == .orderedAscending
            case (_?, nil): true
            default: false
            }
        }
        return unplaced.isEmpty ? groups : groups + [SessionGroup(project: nil, sessions: unplaced)]
    }
}

/// What the state of a session is judged from.
struct SessionStateEvidence {
    var origin = SessionOrigin.desktop
    /// Whether a validated record was read.
    var recorded = true
    /// nil: the record gave no word that is known.
    var status: ClaudeState?
    var startedAt: Date
    /// A shell or build tool the session started is still open.
    var commandOpen = false
    /// Of the session and everything in its tree.
    var load = TaskDetectors.Load.unobserved
    /// Seconds since activity was last seen in the tree; nil when none ever was.
    var lastActivity: Double?
}

final class SessionModel: @unchecked Sendable {
    /// Seconds a session has to have been waiting, with nothing going on, before it is "boşta".
    static let idleAfter = 1_800.0

    struct Environment {
        var info: (ProcessIdentity) -> ProcessIdentityInfo? = { IdentityEngine.shared.info(for: $0) }
        var activity: (ProcessIdentity) -> ProcessActivity? = { ActivityLedger.shared.activity(for: $0) }
        /// Private macOS call, absent when the symbol is; parent links and remembered launchers
        /// then stand alone.
        var responsible: (pid_t) -> pid_t? = ProtectionLedger.systemResponsible
        var identity: (pid_t) -> ProcessIdentity? = { ProcessRecord.link($0)?.identity }
        var date: () -> Date = { Date() }
        var access: () -> AccessLevel = { FullDiskProbe.shared.level() }
    }

    private enum Bucket: Equatable { case session(pid_t), shared, detached(from: pid_t?) }

    private let lock = NSLock()
    /// Confined to `lock`.
    private let sources: IdentitySources
    private let environment: Environment

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
         environment: Environment = Environment()) {
        sources = IdentitySources(home: home, access: environment.access)
        self.environment = environment
    }

    private static func isClaudeApp(_ record: ProcessRecord) -> Bool {
        // Claude Code's own bundle is spelt "claude.app".
        record.path?.contains("/Claude.app/Contents/") == true
    }

    private func family(_ record: ProcessRecord) -> ProcessFamily {
        if let family = environment.info(record.identity)?.family { return family }
        if record.executableName == "claude" { return .claudeCode }
        if Policy.isCodex(record) { return .codex }
        return ["zsh", "bash", "fish", "sh", "tcsh", "ksh"].contains(record.executableName) ? .shell : .other
    }

    private func isClaudeCode(_ record: ProcessRecord) -> Bool {
        record.executableName == "claude" || record.path?.contains("/.local/share/claude/versions/") == true
            || environment.info(record.identity)?.family == .claudeCode
    }

    /// Takes a full inventory with counters.
    func snapshot(_ records: [pid_t: ProcessRecord], at now: SuspendingClock.Instant = .now) -> SessionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        _ = sources.accessChanged()
        sources.refresh()
        let ordered = records.values.sorted {
            ($0.identity.startSeconds, $0.identity.startMicros, $0.identity.pid)
                < ($1.identity.startSeconds, $1.identity.startMicros, $1.identity.pid)
        }
        let lineage = records.mapValues { $0.lineage(in: records) }

        // A Claude Code process is a session when it has a record. One without is listed, as
        // uncertain, only when it is not part of another.
        let candidates = ordered.filter(isClaudeCode)
        let candidatePIDs = Set(candidates.map(\.identity.pid))
        var found: [pid_t: ClaudeSessionRecord] = [:]
        for record in candidates {
            found[record.identity.pid] = autoreleasepool { sources.claudeRecord(record.identity) }
        }
        let roots = candidates.filter { record in
            found[record.identity.pid] != nil
                || !lineage[record.identity.pid, default: []].contains { candidatePIDs.contains($0.identity.pid) }
        }
        let placed = place(ordered, records: records, lineage: lineage, roots: Set(roots.map(\.identity.pid)))

        var buckets: [pid_t: [ProcessRecord]] = [:], orphans: [pid_t: [ProcessRecord]] = [:]
        var shared: [ProcessRecord] = [], detached: [ProcessRecord] = []
        for record in ordered {
            switch placed[record.identity.pid]?.bucket {
            case .session(let root): buckets[root, default: []].append(record)
            case .shared: shared.append(record)
            case .detached(let root):
                detached.append(record)
                if let root { orphans[root, default: []].append(record) }
            case nil: break
            }
        }
        func members(_ list: [ProcessRecord], first root: pid_t? = nil) -> [SessionMember] {
            var tree = ProcessTree.ordered(list)
            // The launch wrapper is above the session in the parent chain; the session still comes first.
            if let root, let index = tree.firstIndex(where: { $0.0.identity.pid == root }), index > 0 {
                tree.insert(tree.remove(at: index), at: 0)
            }
            return tree.map { record, depth in
                var session: ProcessIdentity?
                if case .detached(let root?)? = placed[record.identity.pid]?.bucket {
                    session = records[root]?.identity
                }
                return SessionMember(record: record, depth: depth, family: family(record),
                                     link: placed[record.identity.pid]?.link ?? .tree,
                                     parentName: record.parent == 1 ? "launchd"
                                        : record.parent(in: records)?.executableName,
                                     session: session)
            }
        }

        let identifiers = roots.compactMap { found[$0.identity.pid] }
        let sessionCounts = Dictionary(identifiers.compactMap { $0.sessionID.map { ($0, 1) } }, uniquingKeysWith: +)
        let hostCounts = Dictionary(identifiers.compactMap { $0.hostID.map { ($0, 1) } }, uniquingKeysWith: +)
        let date = environment.date()

        let sessions = roots.map { root in
            let pid = root.identity.pid
            let record = found[pid]
            let list = members(buckets[pid] ?? [root], first: pid)

            let identification: SessionClaim<Bool>
            if let record {
                let repeated = record.sessionID.map { sessionCounts[$0, default: 0] > 1 } == true
                    || record.hostID.map { hostCounts[$0, default: 0] > 1 } == true
                identification = repeated
                    ? SessionClaim(true, .likely, "Aynı oturum kimliği birden çok süreçte görülüyor.")
                    : SessionClaim(true, .verified, "Oturum kaydı PID ve başlangıç zamanıyla eşleşiyor.")
            } else {
                identification = SessionClaim(false, .unknown,
                                              "Geçerli oturum kaydı yok; bu süreç bir oturum olmayabilir.")
            }

            let origin: SessionClaim<SessionOrigin>
            if let record {
                origin = record.session.fromDesktopApp
                    ? SessionClaim(.desktop, .verified, "Oturum kaydı Claude Desktop bildiriyor.")
                    : SessionClaim(.terminal, .likely, "Oturum kaydı Claude Desktop bildirmiyor.")
            } else if lineage[pid, default: []].contains(where: Self.isClaudeApp) {
                origin = SessionClaim(.desktop, .likely, "Claude uygulamasının altında çalışıyor.")
            } else {
                origin = SessionClaim(.unknown, .unknown, "Oturum kaydı ve Claude uygulaması bağı yok.")
            }

            var evidence = SessionStateEvidence(origin: origin.value, recorded: record != nil, status: record?.state,
                                                startedAt: root.startedAt)
            // What has come loose from the session still speaks against calling it idle.
            let attached = list + members(orphans[pid] ?? [])
            evidence.commandOpen = Self.commandOpen(attached, root: pid, lineage: lineage)
            evidence.load = .quiet
            for member in attached {
                let activity = environment.activity(member.record.identity)
                switch TaskDetectors.load(activity, at: now) {
                case .busy: evidence.load = .busy
                case .unobserved: if evidence.load != .busy { evidence.load = .unobserved }
                case .quiet: break
                }
                if let active = activity?.lastActiveAt {
                    let age = TaskDetectors.seconds(from: active, to: now)
                    evidence.lastActivity = min(evidence.lastActivity ?? age, age)
                }
            }

            let memory = SessionMemory(list.map(\.footprint))
            let holding: SessionClaim<SessionMemory>
            if memory.unmeasured > 0 {
                holding = SessionClaim(memory, .unknown, "Bazı süreçlerin belleği okunamadı.")
            } else if record == nil {
                holding = SessionClaim(memory, .likely, "Süreç ağacı ölçüldü; oturum olduğu doğrulanmadı.")
            } else {
                holding = SessionClaim(memory, .verified, "Süreçlerin tümü üst süreç zinciriyle bağlı ve ölçüldü.")
            }

            return SessionEntry(id: root.identity, title: record?.title, origin: origin,
                                identification: identification, interactive: record?.session.interactive,
                                sessionID: record?.sessionID, hostID: record?.hostID, project: project(record),
                                members: list, memory: holding, state: Self.state(evidence, at: date))
        }
        return SessionSnapshot(sessions: sessions, shared: members(shared), detached: members(detached))
    }

    private func project(_ record: ClaudeSessionRecord?) -> SessionClaim<SessionProject?> {
        guard let cwd = record?.workingDirectory, let project = sources.sessionProject(workingDirectory: cwd) else {
            return SessionClaim(nil, .unknown, "Çalışma klasörü oturum kaydından okunamadı.")
        }
        switch project.basis {
        case .marked where project.name != nil:
            return SessionClaim(project, .verified, "Oturumun klasörü bir proje kökünün içinde.")
        case .folder where project.name != nil:
            return SessionClaim(project, .likely, "Proje işareti yok; oturumun klasörü esas alındı.")
        case .protected:
            return SessionClaim(project, .unknown, "Korunan klasör; Tam Disk Erişimi olmadan adı gösterilmiyor.")
        default:
            return SessionClaim(project, .unknown, "Klasör adı gösterilebilecek bir proje klasörü değil.")
        }
    }

    // MARK: Partition

    /// Where each process that is Claude's is counted: under the nearest session above it, else with
    /// the application, else by what it was last tied to.
    private func place(_ ordered: [ProcessRecord], records: [pid_t: ProcessRecord],
                       lineage: [pid_t: [ProcessRecord]], roots: Set<pid_t>)
    -> [pid_t: (bucket: Bucket, link: SessionLink)] {
        var placed: [pid_t: (bucket: Bucket, link: SessionLink)] = [:]
        var children: [pid_t: [pid_t]] = [:]
        for record in ordered {
            if let parent = record.parent(in: records) {
                children[parent.identity.pid, default: []].append(record.identity.pid)
            }
        }
        func chain(_ record: ProcessRecord) -> [ProcessRecord] { [record] + lineage[record.identity.pid, default: []] }

        for record in ordered {
            let pid = record.identity.pid
            if let root = chain(record).first(where: { roots.contains($0.identity.pid) }) {
                placed[pid] = (.session(root.identity.pid), .tree)
            } else if record.executableName == "disclaimer", let only = children[pid], only.count == 1,
                      roots.contains(only[0]) {
                placed[pid] = (.session(only[0]), .wrapper)
            } else if chain(record).contains(where: Self.isClaudeApp) {
                placed[pid] = (.shared, .tree)
            }
        }

        // The one macOS holds responsible, and the launcher seen while it was still the parent.
        // Neither counts when it started later, which is what a reused PID looks like.
        var responsibleOwners: [pid_t: ProcessRecord?] = [:]
        func valid(_ owner: ProcessRecord, above record: ProcessRecord) -> ProcessRecord? {
            owner.identity != record.identity && owner.identity.startedBeforeOrAt(record.identity) ? owner : nil
        }
        func responsible(_ record: ProcessRecord) -> ProcessRecord? {
            let pid = record.identity.pid
            if let known = responsibleOwners[pid] { return known }
            var owner: ProcessRecord?
            if let other = environment.responsible(pid), environment.identity(pid) == record.identity {
                owner = records[other].flatMap { valid($0, above: record) }
            }
            responsibleOwners[pid] = .some(owner)
            return owner
        }
        func launcher(_ record: ProcessRecord) -> Launcher? {
            environment.info(record.identity)?.launcher?.value
        }

        /// The session a placed process belongs or belonged to.
        func home(_ pid: pid_t) -> pid_t? {
            switch placed[pid]?.bucket {
            case .session(let root): root
            case .detached(let root): root
            default: nil
            }
        }

        // Orphans that can be told apart by session. Repeated, because one may lead to another that
        // is placed later in the same pass.
        var changed = true
        while changed {
            changed = false
            for record in ordered where placed[record.identity.pid] == nil {
                for element in chain(record) {
                    var tied: (root: pid_t, link: SessionLink)?
                    if let known = placed[element.identity.pid], case .detached(let root?) = known.bucket {
                        tied = (root, known.link)
                    } else if let owner = responsible(element), let root = home(owner.identity.pid) {
                        tied = (root, .responsible)
                    } else if let pid = launcher(element)?.pid,
                              records[pid].flatMap({ valid($0, above: element) }) != nil, let root = home(pid) {
                        tied = (root, .remembered)
                    }
                    guard let tied, records[tied.root]?.identity.startedBeforeOrAt(record.identity) == true
                    else { continue }
                    placed[record.identity.pid] = (.detached(from: tied.root), tied.link)
                    changed = true
                    break
                }
            }
        }

        for record in ordered where placed[record.identity.pid] == nil {
            let above = chain(record)
            if above.contains(where: { launcher($0)?.name == "Claude Code" }) {
                placed[record.identity.pid] = (.detached(from: nil), .remembered)
            } else if above.contains(where: { $0.path?.contains("/Claude/Claude Extensions/") == true }) {
                placed[record.identity.pid] = (.shared, .bundle)
            } else if above.contains(where: {
                responsible($0).map { placed[$0.identity.pid]?.bucket == .shared || Self.isClaudeApp($0) } == true
            }) {
                placed[record.identity.pid] = (.shared, .responsible)
            } else if above.contains(where: { launcher($0)?.name == "Claude" }) {
                placed[record.identity.pid] = (.shared, .remembered)
            }
        }
        return placed
    }

    // MARK: State

    /// A shell or build tool of the session's own; one that only starts an MCP server, or that such
    /// a server started, is not a command.
    private static func commandOpen(_ members: [SessionMember], root: pid_t,
                                    lineage: [pid_t: [ProcessRecord]]) -> Bool {
        let servers = members.filter { $0.family == .mcpServer }.map(\.record.identity.pid)
        let serverSet = Set(servers)
        let above = Set(servers.flatMap { lineage[$0, default: []].map(\.identity.pid) })
        return members.contains { member in
            let pid = member.record.identity.pid
            return pid != root && [.shell, .buildTool].contains(member.family) && !above.contains(pid)
                && !lineage[pid, default: []].contains { serverSet.contains($0.identity.pid) }
        }
    }

    /// Missing or old evidence never makes a session idle.
    static func state(_ evidence: SessionStateEvidence, at date: Date) -> SessionClaim<SessionState> {
        func unknown(_ reason: String) -> SessionClaim<SessionState> { SessionClaim(.unknown, .unknown, reason) }
        guard evidence.recorded else { return unknown("Geçerli oturum kaydı yok.") }
        guard evidence.origin == .desktop else {
            return unknown("Terminal/CLI oturumu yalnız tanınır; durumu değerlendirilmez.")
        }
        if evidence.commandOpen {
            // A command left hanging looks the same as one at work, so quiet lowers the confidence.
            return evidence.load == .busy
                ? SessionClaim(.active, .verified, "Oturumun başlattığı bir komut çalışıyor.")
                : SessionClaim(.active, .likely,
                               "Oturumun başlattığı bir komut hâlâ açık; şu an işlem etkinliği görülmüyor.")
        }
        if evidence.status?.status == .busy {
            return SessionClaim(.active, .likely, "Oturum kaydı süren bir görev bildiriyor.")
        }
        if evidence.load == .busy {
            return SessionClaim(.active, .likely, "Oturumda veya başlattığı süreçlerde işlem etkinliği var.")
        }
        guard let status = evidence.status else {
            return unknown("Oturum kaydındaki durum okunamadı veya tanınmıyor.")
        }
        guard evidence.load == .quiet else { return unknown("Bağlı süreçler henüz yeterince gözlenmedi.") }

        // Written by this process, and not in the future. The record keeps milliseconds.
        let waited = status.since.flatMap { since -> Double? in
            let seconds = date.timeIntervalSince(since)
            return since >= evidence.startedAt.addingTimeInterval(-0.001) && seconds >= 0 ? seconds : nil
        }
        guard let waited else {
            return SessionClaim(.waiting, .likely, "Oturum yeni istek bekliyor; ne zamandır beklediği bilinmiyor.")
        }
        // Whole minutes, rounded down: the text never says more than was waited.
        let minutes = "\(Int(min(waited / 60, 10_000_000))) dakikadır "
        if waited >= idleAfter, evidence.lastActivity.map({ $0 >= idleAfter }) != false {
            return SessionClaim(.idle, .likely, "Oturum \(minutes)yeni istek bekliyor; bağlı süreçler sessiz.")
        }
        return SessionClaim(.waiting, .likely, waited >= idleAfter
            ? "Oturum istek bekliyor, ama son 30 dakikada bağlı süreçlerde etkinlik görüldü."
            : "Oturum \(minutes)yeni istek bekliyor.")
    }
}

/// Whether a PID still belongs to the process it was listed for. Only `.same` may be acted on.
enum PIDCheck: Equatable {
    case same, reused, gone, unverifiable

    static func of(_ identity: ProcessIdentity,
                   current: (pid_t) -> ProcessIdentity? = { ProcessRecord.link($0)?.identity },
                   hasExited: (ProcessIdentity) -> Bool = ProcessRecord.hasExited) -> Self {
        if let now = current(identity.pid) { return now == identity ? .same : .reused }
        return hasExited(identity) ? .gone : .unverifiable
    }
}

/// The text behind "Ayrıntıları kopyala": what is needed to find one process in Activity Monitor.
/// No title, command line, folder or session identifier.
struct ProcessDetailText {
    var pid: pid_t
    var name: String?
    var user: String?
    var parentPID: pid_t?
    var parentName: String?
    /// Nanoseconds.
    var cpuTime: UInt64?
    var footprint: UInt64?
    var started: Date?

    func text(timeZone: TimeZone = .current) -> String {
        let missing = "okunamadı"
        /// A name is one line: whatever could start another is taken out.
        func line(_ value: String?) -> String {
            let kept = String(String.UnicodeScalarView((value ?? "").unicodeScalars.filter {
                !CharacterSet.controlCharacters.union(.newlines).contains($0)
            }.prefix(128)))
            return kept.isEmpty ? missing : kept
        }
        // Hundredths of a second, rounded down.
        let cpu = cpuTime.map { nanoseconds in
            let hundredths = nanoseconds / 10_000_000
            return String(format: "%llu:%02llu:%02llu,%02llu", hundredths / 360_000, hundredths / 6_000 % 60,
                          hundredths / 100 % 60, hundredths % 100)
        }
        let start = started.map { date in
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = timeZone
            format.dateFormat = "yyyy-MM-dd HH:mm:ss xx"
            return format.string(from: date)
        }
        return [
            "PID: \(pid)",
            "Süreç adı: " + line(name),
            "Kullanıcı: " + line(user),
            "Üst süreç PID: " + (parentPID.map(String.init) ?? missing),
            "Üst süreç adı: " + line(parentName),
            "CPU süresi: " + (cpu ?? missing),
            "Bellek: " + (footprint.map { "yaklaşık " + SessionMemory.megabytes($0) } ?? missing),
            "Başlangıç: " + (start ?? missing)
        ].joined(separator: "\n")
    }
}

extension ProcessDetailText {
    init(_ member: SessionMember, user: String?) {
        let record = member.record
        self.init(pid: record.identity.pid, name: record.executableName, user: user, parentPID: record.parent,
                  parentName: member.parentName, cpuTime: record.counters?.cpu, footprint: member.footprint,
                  started: record.startedAt)
    }
}
