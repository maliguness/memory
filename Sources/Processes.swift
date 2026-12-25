import Darwin
import Foundation

struct ProcessIdentity: Hashable {
    let pid: pid_t
    let uid: uid_t
    let startSeconds: UInt64
    let startMicros: UInt64

    func startedBeforeOrAt(_ other: Self) -> Bool {
        (startSeconds, startMicros) <= (other.startSeconds, other.startMicros)
    }
}

struct ProcessCounters {
    let footprint: UInt64
    /// Accumulated user + system time in nanoseconds.
    let cpu: UInt64
    let diskRead: UInt64
    let diskWrite: UInt64
}

struct ProcessRecord {
    let identity: ProcessIdentity
    let parent: pid_t
    let flags: UInt32
    let path: String?
    let name: String
    let counters: ProcessCounters?
    /// nil: not read.
    var terminal: TerminalState? = nil

    var executableName: String { path.map { ($0 as NSString).lastPathComponent } ?? name }

    var isMATLABEntry: Bool {
        ["matlab", "matlab_maca64", "matlab_maci64"].contains(executableName.lowercased())
            && path?.localizedCaseInsensitiveContains("/MATLAB") == true
    }

    var isBundled: Bool { path?.contains(".app/") == true }

    var startedAt: Date {
        Date(timeIntervalSince1970: Double(identity.startSeconds) + Double(identity.startMicros) / 1_000_000)
    }

    func parent(in records: [pid_t: Self]) -> Self? {
        guard let record = records[parent], record.identity != identity,
              record.identity.startedBeforeOrAt(identity) else { return nil }
        return record
    }

    func lineage(in records: [pid_t: Self]) -> [Self] {
        var seen: Set<ProcessIdentity> = [identity]
        var chain: [Self] = []
        var current = self
        while let next = current.parent(in: records), seen.insert(next.identity).inserted {
            chain.append(next)
            current = next
        }
        return chain
    }

    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0,
              info.pbi_status != UInt32(SZOMB) else { return nil }
        return info
    }

    static func identity(_ info: proc_bsdinfo) -> ProcessIdentity {
        ProcessIdentity(pid: pid_t(info.pbi_pid), uid: info.pbi_uid,
                        startSeconds: info.pbi_start_tvsec, startMicros: info.pbi_start_tvusec)
    }

    static func executablePath(_ pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is not imported from libproc.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        // A zero timebase makes every CPU reading unavailable instead of wrong.
        guard mach_timebase_info(&info) == KERN_SUCCESS else { return mach_timebase_info_data_t() }
        return info
    }()

    /// `proc_pid_rusage` reports CPU times in Mach absolute time units, not nanoseconds.
    static func nanoseconds(machTicks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        let n = UInt64(numer), d = UInt64(denom)
        return machTicks / d * n + machTicks % d * n / d
    }

    static func counters(_ pid: pid_t) -> ProcessCounters? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0, timebase.numer > 0, timebase.denom > 0 else { return nil }
        return ProcessCounters(footprint: usage.ri_phys_footprint,
                               cpu: nanoseconds(machTicks: usage.ri_user_time + usage.ri_system_time,
                                                numer: timebase.numer, denom: timebase.denom),
                               diskRead: usage.ri_diskio_bytesread, diskWrite: usage.ri_diskio_byteswritten)
    }

    static func read(_ pid: pid_t, withCounters: Bool = true) -> Self? {
        guard let first = bsdInfo(pid), first.pbi_uid == getuid() || first.pbi_ruid == getuid() else { return nil }
        let firstIdentity = identity(first)
        let path = executablePath(pid)
        let counters = withCounters ? counters(pid) : nil
        guard var last = bsdInfo(pid), identity(last) == firstIdentity else { return nil }
        let name = withUnsafeBytes(of: &last.pbi_name) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return Self(identity: firstIdentity, parent: pid_t(last.pbi_ppid), flags: last.pbi_flags,
                    path: path, name: name.isEmpty ? "Süreç \(pid)" : name, counters: counters,
                    terminal: TerminalState(last))
    }

    /// True only when the exit is confirmed; an inconclusive lookup counts as still running.
    static func hasExited(_ identity: ProcessIdentity) -> Bool {
        if let info = bsdInfo(identity.pid) { return self.identity(info) != identity }
        return kill(identity.pid, 0) == -1 && errno == ESRCH
    }

    private static func listedPIDs(_ filter: Int32, _ value: UInt32 = getuid()) -> [pid_t] {
        let stride = MemoryLayout<pid_t>.stride
        var capacity = max(128, Int(proc_listpids(UInt32(filter), value, nil, 0)) / stride + 64)
        for _ in 0..<3 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bytes = pids.withUnsafeMutableBytes {
                proc_listpids(UInt32(filter), value, $0.baseAddress, Int32($0.count))
            }
            guard bytes > 0 else { return [] }
            let count = Int(bytes) / stride
            if count < capacity { return Array(pids.prefix(count)) }
            capacity *= 2
        }
        return []
    }

    static func collect(withCounters: Bool = true) -> [pid_t: Self] {
        // Include real and effective UID inventories, as privileged user helpers can differ.
        let pids = Set(listedPIDs(PROC_UID_ONLY)).union(listedPIDs(PROC_RUID_ONLY))
        var records: [pid_t: Self] = [:]
        for pid in pids where pid > 1 { records[pid] = read(pid, withCounters: withCounters) }
        return records
    }

    /// Whose a PID is right now, and under which parent.
    static func link(_ pid: pid_t) -> (identity: ProcessIdentity, parent: pid_t)? {
        bsdInfo(pid).map { (identity($0), pid_t($0.pbi_ppid)) }
    }

    /// The roots with their ancestors and descendants, without counters. Not a full inventory.
    /// Children are listed by PID, so a process is only walked into once it is confirmed to be
    /// the same one before and after that listing, still under the parent it was found under.
    /// The parameters exist so that PID reuse can be reproduced.
    static func subtree(of roots: [ProcessIdentity], limit: Int = 512,
                        link: (pid_t) -> (identity: ProcessIdentity, parent: pid_t)? = Self.link,
                        read: (pid_t) -> Self? = { Self.read($0, withCounters: false) },
                        children: (pid_t) -> [pid_t] = { Self.listedPIDs(PROC_PPID_ONLY, UInt32($0)) })
    -> [pid_t: Self] {
        var records: [pid_t: Self] = [:]
        var seen: Set<pid_t> = []
        var pending: [(pid: pid_t, parent: ProcessIdentity)] = []
        var confirmed: [pid_t] = []
        for root in roots where seen.insert(root.pid).inserted {
            guard let record = read(root.pid), record.identity == root else { continue }
            records[root.pid] = record
            confirmed.append(root.pid)
            let listed = children(root.pid)
            guard link(root.pid)?.identity == root else { continue }
            pending += listed.map { ($0, root) }
        }
        while let (pid, parent) = pending.popLast(), seen.count < limit {
            guard pid > 1, seen.insert(pid).inserted else { continue }
            let before = link(pid)
            let record = read(pid)
            // Decided last, whether or not the walk stops here. A record is consistent in itself, so
            // it is kept unless the parent it names now belongs to another process: the ledger would
            // follow that number. A parent that has merely exited answers nothing, and it stays.
            defer {
                if record?.parent != parent.pid || link(parent.pid).map({ $0.identity == parent }) != false {
                    records[pid] = record
                }
            }
            guard let before, before.parent == parent.pid else { continue }
            let listed = children(pid)
            guard let after = link(pid), after.identity == before.identity, after.parent == parent.pid,
                  link(parent.pid)?.identity == parent else { continue }
            pending += listed.map { ($0, before.identity) }
        }
        for root in confirmed {
            var next = records[root]?.parent
            while let pid = next, pid > 1, records[pid] == nil {
                records[pid] = read(pid)
                next = records[pid]?.parent
            }
        }
        return records
    }
}

struct AppIdentity: Hashable {
    let process: ProcessIdentity
    let bundleID: String
    let bundlePath: String
    let executablePath: String
    let launchDate: Date
    var launchExecutablePath: String? = nil
}

struct AppRoot: Hashable {
    let identity: AppIdentity

    var pid: pid_t { identity.process.pid }

    func matches(_ record: ProcessRecord) -> Bool {
        identity.process == record.identity && identity.executablePath == record.path
    }
}

struct ProcessGroups {
    let groups: [pid_t: [ProcessRecord]]
    let unassigned: [ProcessRecord]

    static func assign(records: [pid_t: ProcessRecord], roots: [AppRoot],
                       workspacePIDs: Set<pid_t> = []) -> Self {
        let valid = Dictionary(roots.compactMap { root in
            records[root.pid].flatMap { root.matches($0) ? (root.pid, root) : nil }
        }, uniquingKeysWith: { first, _ in first })
        let otherRootPIDs = workspacePIDs.union(roots.map(\.pid)).subtracting(valid.keys)
        var groups: [pid_t: [ProcessRecord]] = [:]
        var unassigned: [ProcessRecord] = []

        for record in records.values {
            if otherRootPIDs.contains(record.identity.pid)
                || (record.isMATLABEntry && record.parent == 1 && valid[record.identity.pid] == nil) {
                unassigned.append(record)
                continue
            }

            // A PID can belong to exactly one bucket, even if both signals agree.
            let chain = record.lineage(in: records).prefix { $0.identity.uid == record.identity.uid }
            let anchor = chain.first { valid[$0.identity.pid] != nil || otherRootPIDs.contains($0.identity.pid) }
            let ancestor = anchor.flatMap { valid[$0.identity.pid]?.pid }
            let bundleOwners = valid.values.filter {
                record.path?.hasPrefix($0.identity.bundlePath + "/") == true
            }
            let longest = bundleOwners.map { $0.identity.bundlePath.count }.max()
            let specific = bundleOwners.filter { $0.identity.bundlePath.count == longest }
            let owner: pid_t?
            if valid[record.identity.pid] != nil {
                owner = record.identity.pid
            } else if let ancestor {
                // Distinct ownership signals conflict. A shared bundle containing the
                // ancestor is compatible with ancestry disambiguating multiple instances.
                owner = specific.isEmpty || specific.contains { $0.pid == ancestor } ? ancestor : nil
            } else if anchor == nil, specific.count == 1, let root = specific.first,
                      root.identity.process.startedBeforeOrAt(record.identity) {
                owner = root.pid
            } else {
                owner = nil
            }
            if let owner {
                groups[owner, default: []].append(record)
            } else {
                unassigned.append(record)
            }
        }
        return Self(groups: groups, unassigned: unassigned)
    }

}
