import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt

// What is known about a process or app beside its counters. Kept in memory only.
// Throughout, nil means the reading failed or was refused; empty means it was read and there was none.

enum ListeningProtocol: Hashable {
    case tcp, udp
}

/// Protocol and port only: no addresses.
struct ListeningPort: Hashable {
    let proto: ListeningProtocol
    let port: UInt16
}

/// A process's open descriptors, by PID: the caller confirms afterwards whose PID it was.
enum Descriptors {
    static func list(_ pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        errno = 0
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return needed == 0 && errno == 0 ? [] : nil }
        var capacity = Int(needed) / stride + 8
        for _ in 0..<3 {
            guard capacity <= Int(Int32.max) / stride else { return nil }
            var files = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            errno = 0
            let bytes = files.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard bytes > 0 else { return bytes == 0 && errno == 0 ? [] : nil }
            // A partial record means the answer cannot be trusted.
            guard Int(bytes) % stride == 0 else { return nil }
            let count = Int(bytes) / stride
            // A full buffer may have been truncated.
            if count < capacity { return Array(files.prefix(count)) }
            capacity *= 2
        }
        return nil
    }

    /// Open descriptors by `PROX_FDTYPE_*`.
    static func counts(_ files: [proc_fdinfo]) -> [UInt32: Int] {
        files.reduce(into: [:]) { $0[$1.proc_fdtype, default: 0] += 1 }
    }

    /// nil when any socket still open could not be read, as the set would then be incomplete.
    static func listening(_ pid: pid_t, _ files: [proc_fdinfo]) -> Set<ListeningPort>? {
        var ports: Set<ListeningPort> = []
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        var info = socket_fdinfo()
        for file in files where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            errno = 0
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                // Closed, or reused for something else, since the listing.
                if errno == EBADF || errno == ENOENT || errno == ENOTSOCK { continue }
                return nil
            }
            if let port = listeningPort(info.psi) { ports.insert(port) }
        }
        return ports
    }

    /// A TCP socket in LISTEN, or a UDP socket bound to a port and connected to no peer.
    private static func listeningPort(_ socket: socket_info) -> ListeningPort? {
        let proto: ListeningProtocol
        let local: Int32
        if socket.soi_kind == SOCKINFO_TCP, socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN {
            proto = .tcp
            local = socket.soi_proto.pri_tcp.tcpsi_ini.insi_lport
        } else if socket.soi_kind == SOCKINFO_IN, socket.soi_protocol == IPPROTO_UDP,
                  socket.soi_proto.pri_in.insi_fport == 0 {
            proto = .udp
            local = socket.soi_proto.pri_in.insi_lport
        } else { return nil }
        // The kernel keeps the port in network byte order.
        let port = UInt16(truncatingIfNeeded: local).bigEndian
        return port == 0 ? nil : ListeningPort(proto: proto, port: port)
    }
}

enum PowerAssertions {
    /// Assertion types per PID, for every process on the system.
    static func byProcess() -> [pid_t: Set<String>]? {
        var copy: Unmanaged<CFDictionary>?
        let result = IOPMCopyAssertionsByProcess(&copy)
        let dictionary = copy?.takeRetainedValue() as NSDictionary?
        // No dictionary is no answer, not an answer of none.
        return result == kIOReturnSuccess ? dictionary.flatMap(parse) : nil
    }

    /// Only types are kept: assertion names can carry file names and addresses.
    static func parse(_ dictionary: NSDictionary?) -> [pid_t: Set<String>]? {
        var types: [pid_t: Set<String>] = [:]
        for (key, value) in dictionary ?? [:] {
            guard let holder = (key as? NSNumber)?.int32Value,
                  let assertions = value as? [[String: Any]] else { return nil }
            for assertion in assertions {
                // Without a level it cannot be told whether the assertion is on.
                // Bridging to Int refuses a fraction, which truncation would turn into "off".
                guard let level = assertion[kIOPMAssertionLevelKey] as? Int else { return nil }
                if level == 0 { continue }
                guard let type = assertion[kIOPMAssertionTypeKey] as? String else { return nil }
                types[holder, default: []].insert(type)
                // A daemon such as coreaudiod holds these for the app. The key is not in the public
                // headers (`pmset` reads it); without it only the holder is credited.
                if let behalf = (assertion["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value {
                    types[behalf, default: []].insert(type)
                }
            }
        }
        return types
    }
}

/// The controlling terminal of a process, and whether it is in that terminal's foreground job.
enum TerminalState: Equatable {
    case detached
    /// `foreground` is nil when the terminal names no foreground job.
    case attached(device: UInt32, foreground: Bool?)

    init(_ info: proc_bsdinfo) {
        guard info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0, info.e_tdev != UInt32.max else {
            self = .detached
            return
        }
        self = .attached(device: info.e_tdev,
                         foreground: info.e_tpgid == 0 ? nil : info.pbi_pgid == info.e_tpgid)
    }
}

/// General input idle time. Reading it needs no permission and reveals no input.
enum UserPresence {
    /// Input within this many seconds counts as the user being there.
    static let awayAfter = 300.0

    static func idleSeconds() -> Double? {
        // `kCGAnyInputEventType`, which is not imported.
        guard let any = CGEventType(rawValue: ~0) else { return nil }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any)
    }

    static func isPresent(idle: Double?) -> Bool? {
        guard let idle, idle.isFinite, idle >= 0 else { return nil }
        return idle < awayAfter
    }

    static func current() -> Bool? { isPresent(idle: idleSeconds()) }
}

/// When each app was last in front, for as long as Memory has been watching.
struct ForegroundHistory {
    enum Use: Equatable {
        case inFront
        case leftAt(Date)
        /// Not in front at any time since watching began.
        case notSince(Date)
    }

    let since: Date
    private(set) var current: ForegroundKey?
    private(set) var last: [ForegroundKey: Date] = [:]
    /// Since when watching has been without a break. Time before it never counts as unused.
    private(set) var unbrokenSince: Date

    init(since: Date) {
        self.since = since
        unbrokenSince = since
    }

    /// The Mac slept, or nothing was watching, until `time`. When apps were last used stays known.
    mutating func interrupted(until time: Date) {
        unbrokenSince = max(unbrokenSince, time)
    }

    /// Seconds an app has gone unused while watched without a break; 0 for the one in front.
    func unused(of key: ForegroundKey, at now: Date) -> Double {
        switch use(of: key) {
        case .inFront: 0
        case .leftAt(let date), .notSince(let date): max(0, now.timeIntervalSince(max(date, unbrokenSince)))
        }
    }

    mutating func activate(_ key: ForegroundKey, at time: Date) {
        deactivate(at: time)
        current = key
        last[key] = time
    }

    /// Nothing is in front from here on, as during sleep.
    mutating func deactivate(at time: Date) {
        if let current { last[current] = time }
        current = nil
    }

    /// Drops apps that are no longer running.
    mutating func keep(_ running: Set<ForegroundKey>) {
        last = last.filter { running.contains($0.key) }
    }

    func use(of key: ForegroundKey) -> Use {
        if key == current { return .inFront }
        return last[key].map(Use.leftAt) ?? .notSince(since)
    }
}

/// What happened between two ticks of a watch, told from two clocks: only one of them counts sleep.
enum WatchGap: Equatable {
    case slept(Int)
    /// Awake, but the watch did not run.
    case stalled(Int)

    /// `limit` is how long a watch may go without ticking; the default suits ticks 10 seconds apart.
    static func between(elapsed: Duration, awake: Duration, limit: Duration = .seconds(60)) -> Self? {
        let asleep = (elapsed - awake).components.seconds
        if asleep >= 5 { return .slept(Int(asleep)) }
        return awake >= limit ? .stalled(Int(awake.components.seconds)) : nil
    }
}

/// The foreground history of a watch that may have slept, or missed a switch, without being told.
///
/// Known limit: macOS keeps no "last in front" time to read back, so an app brought forward and left
/// again between two ticks, with its notification lost, stays unseen.
struct ForegroundWatch {
    /// How late a tick may be before it counts as a break: the timer's tolerance and a busy main thread.
    static let slack = Duration.seconds(2)

    private(set) var history: ForegroundHistory
    private var ticked: (wall: ContinuousClock.Instant, awake: SuspendingClock.Instant, next: Duration)?

    init(since: Date) {
        history = ForegroundHistory(since: since)
    }

    /// Once a tick, with what is in front right now (nil: not known) and how soon the next tick is due.
    /// A tick later than the one before promised restarts the unused time; a switch no notification
    /// told of is recorded here.
    @discardableResult
    mutating func tick(front: ForegroundKey?, at date: Date, next: Duration,
                       wall: ContinuousClock.Instant = .now, awake: SuspendingClock.Instant = .now) -> WatchGap? {
        let gap = ticked.flatMap {
            WatchGap.between(elapsed: $0.wall.duration(to: wall), awake: $0.awake.duration(to: awake),
                             limit: $0.next + Self.slack)
        }
        ticked = (wall, awake, next)
        if gap != nil { history.interrupted(until: date) }
        if let front, front != history.current { history.activate(front, at: date) }
        return gap
    }

    mutating func activate(_ key: ForegroundKey, at date: Date) { history.activate(key, at: date) }
    mutating func deactivate(at date: Date) { history.deactivate(at: date) }
    mutating func interrupted(until date: Date) { history.interrupted(until: date) }
    mutating func keep(_ running: Set<ForegroundKey>) { history.keep(running) }
}

/// One reading of what a process holds. `measuredAt` says how old it is.
struct ProcessSignals: Equatable {
    let measuredAt: SuspendingClock.Instant
    /// Power assertion types held by it, or for it.
    let assertions: Set<String>?
    /// Open descriptors by `PROX_FDTYPE_*`.
    let descriptors: [UInt32: Int]?
    let listening: Set<ListeningPort>?
    let terminal: TerminalState?
}

/// The latest signals per process.
final class SignalLedger: @unchecked Sendable {
    static let shared = SignalLedger()

    private let lock = NSLock()
    private var entries: [ProcessIdentity: ProcessSignals] = [:]
    private let hasExited: (ProcessIdentity) -> Bool
    private let assertions: () -> [pid_t: Set<String>]?
    private let identity: (pid_t) -> ProcessIdentity?

    init(hasExited: @escaping (ProcessIdentity) -> Bool = ProcessRecord.hasExited,
         assertions: @escaping () -> [pid_t: Set<String>]? = PowerAssertions.byProcess,
         identity: @escaping (pid_t) -> ProcessIdentity? = { ProcessRecord.link($0)?.identity }) {
        self.hasExited = hasExited
        self.assertions = assertions
        self.identity = identity
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func signals(for identity: ProcessIdentity) -> ProcessSignals? {
        lock.lock()
        defer { lock.unlock() }
        return entries[identity]
    }

    /// Takes a full inventory, read just before: anything missing from it is checked for exit.
    func observe(_ records: some Sequence<ProcessRecord>, at time: SuspendingClock.Instant = .now) {
        let held = assertions()
        var present: Set<ProcessIdentity> = []
        var readings: [ProcessIdentity: ProcessSignals] = [:]
        for record in records {
            present.insert(record.identity)
            let pid = record.identity.pid
            let files = Descriptors.list(pid)
            let listening = files.flatMap { Descriptors.listening(pid, $0) }
            // All of the above was looked up by PID, so it counts only if the PID has not changed hands.
            guard identity(pid) == record.identity else { continue }
            readings[record.identity] = ProcessSignals(measuredAt: time, assertions: held.map { $0[pid] ?? [] },
                                                       descriptors: files.map(Descriptors.counts),
                                                       listening: listening, terminal: record.terminal)
        }
        lock.lock()
        defer { lock.unlock() }
        entries.merge(readings) { _, new in new }
        for identity in entries.keys.filter({ !present.contains($0) }) where hasExited(identity) {
            entries[identity] = nil
        }
    }
}
