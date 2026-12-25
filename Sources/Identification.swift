import Darwin
import Foundation

/// Identifies each process once and keeps the answer for as long as it lives, so that the project
/// and the launcher it was seen with survive the parent's exit. Kept in memory only.
final class IdentityEngine: @unchecked Sendable {
    static let shared = IdentityEngine()

    struct Environment {
        var arguments: (pid_t, Int) -> [String] = { ProcessContext.arguments($0, limit: $1) }
        var workingDirectory: (pid_t) -> String? = ProcessContext.workingDirectory
        var identity: (pid_t) -> ProcessIdentity? = { ProcessRecord.link($0)?.identity }
        var hasExited: (ProcessIdentity) -> Bool = ProcessRecord.hasExited
        var ports: (ProcessIdentity) -> Set<ListeningPort>? = { SignalLedger.shared.signals(for: $0)?.listening }
        var responsible: (pid_t) -> pid_t? = ProtectionLedger.systemResponsible
        var access: () -> AccessLevel = { FullDiskProbe.shared.level() }
    }

    /// A class, so that the table holds a reference and no empty slot the size of an answer.
    private final class Entry {
        /// The executable path, to notice an exec.
        let path: Opaque?
        let info: ProcessIdentityInfo
        /// Further looks for a Claude session file that was not there yet.
        let retries: Int
        /// The last inventory the process was in.
        var seen: Int

        init(path: Opaque?, info: ProcessIdentityInfo, retries: Int, seen: Int) {
            self.path = path
            self.info = info
            self.retries = retries
            self.seen = seen
        }
    }

    private let lock = NSLock()
    private let sources: IdentitySources
    private let environment: Environment
    private var entries: [ProcessIdentity: Entry] = [:]
    private var fresh = 0
    private var inventories = 0

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
         environment: Environment = Environment()) {
        sources = IdentitySources(home: home, access: environment.access)
        self.environment = environment
    }

    /// How many processes have been identified from scratch.
    var identifications: Int { locked { fresh } }
    var count: Int { locked { entries.count } }

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Takes a full inventory: anything missing from it is checked for exit.
    func observe(_ inventory: some Collection<ProcessRecord>) {
        lock.lock()
        defer { lock.unlock() }
        inventories += 1
        // Given or taken away: everything is looked at again, and what was learnt is kept.
        let again = sources.accessChanged()
        var pending: [ProcessRecord] = []
        for record in inventory {
            let known = entries[record.identity]
            known?.seen = inventories
            if !again, let known, known.retries == 0, known.path == record.path.map(Opaque.init) { continue }
            pending.append(record)
        }
        if !pending.isEmpty { identify(pending, among: inventory) }
        for identity in entries.compactMap({ $0.value.seen == inventories ? nil : $0.key })
        where environment.hasExited(identity) {
            entries[identity] = nil
        }
        // Many at once, as on the first look, leaves freed pages behind; hand them back.
        if pending.count >= 32 { malloc_zone_pressure_relief(nil, 0) }
    }

    private func identify(_ pending: [ProcessRecord], among inventory: some Collection<ProcessRecord>) {
        sources.refresh()
        var records: [pid_t: ProcessRecord] = [:]
        for record in inventory { records[record.identity.pid] = record }
        // Parents first, so that a child can take its launcher from them.
        let ordered = pending.sorted {
            ($0.identity.startSeconds, $0.identity.startMicros, $0.identity.pid)
                < ($1.identity.startSeconds, $1.identity.startMicros, $1.identity.pid)
        }
        for record in ordered {
            autoreleasepool { identify(record, among: records) }
        }
    }

    private func identify(_ record: ProcessRecord, among records: [pid_t: ProcessRecord]) {
        let pid = record.identity.pid
        let previous = entries[record.identity]
        let executable = record.executableName
        // A Java command line lists its class path before its main class.
        let limit = executable.lowercased() == "java" ? 256 : 32
        let facts = IdentityRules.needsArguments(record)
            ? CommandFacts.parse(executable: executable, arguments: environment.arguments(pid, limit))
            : CommandFacts()
        let lineage = record.lineage(in: records)
        let project = environment.workingDirectory(pid).flatMap(sources.project(workingDirectory:))
        let rules = IdentityRules(record: record, facts: facts, sources: sources, project: project,
                                  parentServer: parentServer(lineage))
        var info = rules.identify()
        // All of the above was looked up by PID, so it counts only if the PID has not changed hands.
        guard environment.identity(pid) == record.identity else { return }
        launcher(of: record, lineage: lineage, among: records, into: &info)
        let digest = record.path.map(Opaque.init)
        let retrying = previous.map { $0.path == digest } == true
        if let old = previous?.info {
            // A launching process outranks having none, or only the service manager.
            if info.launcher?.value.pid == nil, old.launcher?.value.pid != nil || info.launcher == nil {
                info.launcher = old.launcher
            }
            if info.project == nil { info.project = old.project }
        }
        if !retrying { fresh += 1 }
        let waiting = info.family == .claudeCode && !info.evidence.contains(.sessionFile)
        entries[record.identity] = Entry(path: digest, info: info,
                                         retries: waiting ? (retrying ? max(previous!.retries - 1, 0) : 3) : 0,
                                         seen: inventories)
    }

    private func parentServer(_ lineage: [ProcessRecord]) -> String? {
        for ancestor in lineage.prefix(3) {
            guard let info = entries[ancestor.identity]?.info else { return nil }
            if info.family == .mcpServer {
                return info.taskName.value.split(separator: ":", maxSplits: 1).last
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            }
            guard info.family == .node || info.family == .python || info.family == .shell else { return nil }
        }
        return nil
    }

    private static func launcherName(_ info: ProcessIdentityInfo) -> String? {
        switch info.family {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .app, .appHelper: info.app?.value
        default: nil
        }
    }

    private func launcher(of record: ProcessRecord, lineage: [ProcessRecord],
                          among records: [pid_t: ProcessRecord], into info: inout ProcessIdentityInfo) {
        for ancestor in lineage {
            guard let known = entries[ancestor.identity]?.info, let name = Self.launcherName(known) else { continue }
            info.launcher = Claim(Launcher(name: name, pid: ancestor.identity.pid), .verified)
            info.evidence.insert(.processTree)
            return
        }
        // Across a parent Memory cannot see, such as the root-owned `login` of a terminal.
        if info.family != .systemService, let pid = environment.responsible(record.identity.pid),
           let owner = records[pid], owner.identity != record.identity,
           owner.identity.startedBeforeOrAt(record.identity),
           let known = entries[owner.identity]?.info, let name = Self.launcherName(known), name != info.app?.value {
            info.launcher = Claim(Launcher(name: name, pid: pid), .likely)
            info.evidence.insert(.responsibleProcess)
            return
        }
        if record.parent == 1, [.app, .appHelper, .systemService].contains(info.family) {
            info.launcher = Claim(Launcher(name: "macOS servis yöneticisi", pid: nil), .verified)
        }
    }

    func info(for identity: ProcessIdentity) -> ProcessIdentityInfo? {
        locked { entries[identity].map { current($0.info, identity) } }
    }

    /// The kept answer with what the latest signal reading adds to it.
    private func current(_ info: ProcessIdentityInfo, _ identity: ProcessIdentity) -> ProcessIdentityInfo {
        guard [.node, .python, .java, .mcpServer, .other].contains(info.family),
              let listening = environment.ports(identity) else { return info }
        var info = info
        info.ports = listening.filter { $0.proto == .tcp }.map(\.port).sorted()
        guard !info.ports.isEmpty, info.family == .node || info.family == .python,
              info.kind == .unknown || info.kind == .script else { return info }
        if info.kind == .unknown { info.taskName = Claim("Web sunucusu", .likely) }
        info.kind = .webServer
        info.evidence.insert(.port)
        return info
    }

    /// Display titles. A port is added only where it tells apart processes that would read the same.
    func titles() -> [ProcessIdentity: String] {
        let all = locked { entries.map { ($0.key, current($0.value.info, $0.key)) } }
        let counts = all.reduce(into: [String: Int]()) { $0[$1.1.title, default: 0] += 1 }
        return Dictionary(uniqueKeysWithValues: all.map { identity, info in
            guard counts[info.title, default: 0] > 1, let port = info.ports.first else { return (identity, info.title) }
            return (identity, info.title + " (port \(port))")
        })
    }

    /// Read only when the user asks for a process's detail. nil when it could not be read.
    func openFiles(of identity: ProcessIdentity) -> OpenFiles? {
        guard environment.identity(identity.pid) == identity, let files = Descriptors.list(identity.pid),
              environment.identity(identity.pid) == identity else { return nil }
        var result = OpenFiles()
        for (type, count) in Descriptors.counts(files) {
            switch Int32(type) {
            case PROX_FDTYPE_VNODE: result.files += count
            case PROX_FDTYPE_SOCKET: result.connections += count
            case PROX_FDTYPE_PIPE: result.channels += count
            default: result.other += count
            }
        }
        return result
    }
}
