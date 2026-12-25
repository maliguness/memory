import Darwin
import Foundation

/// What has been observed about one process. Times are awake time. Rates stay nil until two
/// readings at least one window apart exist: unknown is not the same as quiet.
struct ProcessActivity {
    struct Average: Equatable {
        var short: Double
        var long: Double
    }

    let firstSeen: SuspendingClock.Instant
    /// The reading the next window is measured from.
    private(set) var counters: ProcessCounters?
    private(set) var countersAt: SuspendingClock.Instant?
    /// Percent of one core.
    private(set) var cpu: Average?
    /// Bytes read plus written per second.
    private(set) var disk: Average?
    private(set) var footprintMin: UInt64?
    private(set) var footprintMax: UInt64?
    /// Bytes per second, long average.
    private(set) var footprintSlope: Double?
    private(set) var lastActiveAt: SuspendingClock.Instant?
    /// Seconds of quiet, since it was last active, during which the user was there.
    /// nil until a window has been judged with the user's presence known.
    private(set) var quietPresent: Double?
    /// Whether the user was there at the reading the next window is measured from.
    private var presentAtBase: Bool?

    init(firstSeen: SuspendingClock.Instant) {
        self.firstSeen = firstSeen
    }

    mutating func add(_ now: ProcessCounters, at time: SuspendingClock.Instant, present: Bool? = nil) {
        footprintMin = min(footprintMin ?? now.footprint, now.footprint)
        footprintMax = max(footprintMax ?? now.footprint, now.footprint)
        guard let base = counters, let since = countersAt,
              now.cpu >= base.cpu, now.diskRead >= base.diskRead, now.diskWrite >= base.diskWrite else {
            // The first reading, or counters that went backwards: measure from here.
            counters = now
            countersAt = time
            presentAtBase = present
            return
        }
        let elapsed = since.duration(to: time).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard seconds >= ActivityLedger.window else { return }

        let cpuRate = Double(now.cpu - base.cpu) / (seconds * 10_000_000)
        let diskRate = (Double(now.diskRead - base.diskRead) + Double(now.diskWrite - base.diskWrite)) / seconds
        let slope = (Double(now.footprint) - Double(base.footprint)) / seconds
        cpu = Average(short: Self.ewma(cpu?.short, cpuRate, seconds, ActivityLedger.shortTime),
                      long: Self.ewma(cpu?.long, cpuRate, seconds, ActivityLedger.longTime))
        disk = Average(short: Self.ewma(disk?.short, diskRate, seconds, ActivityLedger.shortTime),
                       long: Self.ewma(disk?.long, diskRate, seconds, ActivityLedger.longTime))
        footprintSlope = Self.ewma(footprintSlope, slope, seconds, ActivityLedger.longTime)
        if cpuRate > ActivityLedger.activeCPU || diskRate > ActivityLedger.activeDisk {
            lastActiveAt = time
            quietPresent = 0
        } else if let present, let presentAtBase {
            // Presence is only known at the two ends, so a window counts if the user was there
            // at both and it is short enough for one reading to speak for the other.
            let attended = present && presentAtBase && seconds <= UserPresence.awayAfter
            quietPresent = (quietPresent ?? 0) + (attended ? seconds : 0)
        }
        counters = now
        countersAt = time
        presentAtBase = present
    }

    /// Weighted by the time a reading covers, because the sampling interval varies.
    private static func ewma(_ previous: Double?, _ value: Double, _ seconds: Double, _ timeConstant: Double) -> Double {
        guard let previous else { return value }
        return previous - expm1(-seconds / timeConstant) * (value - previous)
    }
}

/// Activity history per process, kept in memory only.
final class ActivityLedger: @unchecked Sendable {
    static let shared = ActivityLedger()

    /// Shortest span, in seconds, over which a rate is judged.
    static let window = 5.0
    static let shortTime = 60.0
    static let longTime = 600.0
    /// Active means above either threshold over a window.
    static let activeCPU = 1.0
    static let activeDisk = 256.0 * 1024

    private let lock = NSLock()
    private var entries: [ProcessIdentity: ProcessActivity] = [:]
    private let hasExited: (ProcessIdentity) -> Bool

    init(hasExited: @escaping (ProcessIdentity) -> Bool = ProcessRecord.hasExited) {
        self.hasExited = hasExited
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func activity(for identity: ProcessIdentity) -> ProcessActivity? {
        lock.lock()
        defer { lock.unlock() }
        return entries[identity]
    }

    /// Takes a full inventory: anything missing from it is checked for exit.
    func observe(_ records: some Sequence<ProcessRecord>, at time: SuspendingClock.Instant = .now,
                 present user: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        var listed: Set<ProcessIdentity> = []
        for record in records {
            listed.insert(record.identity)
            var entry = entries[record.identity] ?? ProcessActivity(firstSeen: time)
            if let counters = record.counters { entry.add(counters, at: time, present: user) }
            entries[record.identity] = entry
        }
        for identity in entries.keys.filter({ !listed.contains($0) }) where hasExited(identity) {
            entries[identity] = nil
        }
    }
}

/// What a tick with the panel closed has to collect. Lineage is scanned at most every 10 seconds;
/// the counter reading rides on one of those scans.
struct SamplingSchedule {
    enum Scan { case none, lineage, activity }

    private var lineageAt: ContinuousClock.Instant?
    private var activityAt: ContinuousClock.Instant?
    private var signalsAt: ContinuousClock.Instant?

    static func activityPeriod(_ pressure: Pressure?) -> Duration {
        pressure == .warning || pressure == .critical ? .seconds(20) : .seconds(60)
    }

    mutating func closedPanel(at time: ContinuousClock.Instant, pressure: Pressure?) -> Scan {
        guard lineageAt.map({ $0.duration(to: time) >= .seconds(9) }) != false else { return .none }
        lineageAt = time
        // Two seconds of slack, so that timer jitter does not push a reading to the following scan.
        guard activityAt.map({ $0.duration(to: time) >= Self.activityPeriod(pressure) - .seconds(2) }) != false
        else { return .lineage }
        activityAt = time
        return .activity
    }

    /// Signals are read at the activity period, whether the panel is open or closed.
    mutating func signalsDue(at time: ContinuousClock.Instant, pressure: Pressure?) -> Bool {
        guard signalsAt.map({ $0.duration(to: time) >= Self.activityPeriod(pressure) - .seconds(2) }) != false
        else { return false }
        signalsAt = time
        return true
    }

    /// The open panel reads counters on every sample.
    mutating func openPanel(at time: ContinuousClock.Instant) {
        activityAt = time
    }
}

/// Fork events from a few likely agent parents. An event carries no child PID, so it only asks
/// for a quick scan of that parent's subtree, to see an intermediate parent before it exits.
final class ForkWatcher: @unchecked Sendable {
    static let limit = 16
    /// Lets the new child start its own children before the scan.
    static let settle = Duration.milliseconds(100)
    /// Shortest time between two quick scans, however often the parents fork.
    static let gap = Duration.seconds(2)

    private let queue = DispatchQueue(label: "local.maligunes.Memory.fork", qos: .utility)
    private let scan: ([ProcessIdentity]) -> Void
    // Everything below is confined to `queue`.
    private var sources: [ProcessIdentity: any DispatchSourceProcess] = [:]
    private var pending: Set<ProcessIdentity> = []
    private var scheduled = false
    private var scannedAt: ContinuousClock.Instant?
    private var paused = false
    /// Invalidates a scan scheduled before a pause.
    private var generation = 0

    init(scan: @escaping ([ProcessIdentity]) -> Void = ForkWatcher.observeLineage) {
        self.scan = scan
    }

    static func observeLineage(_ parents: [ProcessIdentity]) {
        ProtectionLedger.shared.observe(ProcessRecord.subtree(of: parents))
    }

    static func delay(sinceLastScan elapsed: Duration?) -> Duration {
        elapsed.map { max(settle, gap - $0) } ?? settle
    }

    /// Main executables, lowercased. Warp's is named "stable".
    private static let terminalNames: Set<String> =
        ["terminal", "iterm2", "ghostty", "stable", "kitty", "wezterm-gui", "alacritty"]

    /// Codex first, then Claude, then terminals.
    static func parents(in records: some Sequence<ProcessRecord>) -> [ProcessIdentity] {
        func rank(_ record: ProcessRecord) -> Int? {
            let name = record.executableName.lowercased()
            if name == "codex" || name.hasPrefix("codex-") { return 0 }
            if name == "claude" { return 1 }
            if name == "tmux" || terminalNames.contains(name)
                && record.path?.contains(".app/Contents/MacOS/") == true { return 2 }
            return nil
        }
        return records.compactMap { record in rank(record).map { ($0, record.identity) } }
            .sorted { ($0.0, $0.1.pid) < ($1.0, $1.1.pid) }
            .prefix(limit).map(\.1)
    }

    var watched: Set<ProcessIdentity> { queue.sync { Set(sources.keys) } }

    /// Taken before a sample starts, so that one begun before a sleep cannot restore its parents.
    var ticket: Int { queue.sync { generation } }

    /// Replaces the watched set.
    func watch(_ parents: [ProcessIdentity], ticket: Int? = nil) {
        queue.async { [self] in
            guard !paused, ticket.map({ $0 == generation }) != false else { return }
            let wanted = Set(parents)
            for identity in sources.keys.filter({ !wanted.contains($0) }) {
                sources.removeValue(forKey: identity)?.cancel()
            }
            for identity in wanted where sources[identity] == nil {
                let source = DispatchSource.makeProcessSource(identifier: identity.pid,
                                                              eventMask: [.fork, .exit], queue: queue)
                source.setEventHandler { [weak self] in self?.handle(identity) }
                source.activate()
                // The source attaches by PID, so check whose it is once it is attached.
                guard ProcessRecord.bsdInfo(identity.pid).map(ProcessRecord.identity) == identity else {
                    source.cancel()
                    continue
                }
                sources[identity] = source
            }
        }
    }

    /// Stops watching, for sleep.
    func pause() {
        queue.sync {
            paused = true
            generation += 1
            scheduled = false
            pending = []
            for source in sources.values { source.cancel() }
            sources = [:]
        }
    }

    func resume() {
        queue.sync { paused = false }
    }

    private func handle(_ identity: ProcessIdentity) {
        guard let source = sources[identity] else { return }
        let events = source.data
        if events.contains(.exit) { sources.removeValue(forKey: identity)?.cancel() }
        guard events.contains(.fork) else { return }
        pending.insert(identity)
        guard !scheduled else { return }
        scheduled = true
        let delay = Self.delay(sinceLastScan: scannedAt.map { $0.duration(to: .now) }).components
        let nanoseconds = Int(delay.seconds) * 1_000_000_000 + Int(delay.attoseconds / 1_000_000_000)
        let scheduledIn = generation
        queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds),
                         qos: .utility) { [weak self] in self?.scanPending(scheduledIn) }
    }

    private func scanPending(_ scheduledIn: Int) {
        guard scheduledIn == generation else { return }
        scheduled = false
        // A parent may have exited, and its PID been reused, while the scan was waiting.
        let parents = pending.filter { identity in
            sources[identity] != nil
                && ProcessRecord.bsdInfo(identity.pid).map(ProcessRecord.identity) == identity
        }
        pending = []
        guard !paused, !parents.isEmpty else { return }
        scannedAt = .now
        scan(Array(parents))
    }
}
