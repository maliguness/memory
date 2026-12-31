import AppKit
import Foundation

private func scoringIdentity(_ pid: pid_t) -> ProcessIdentity {
    ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 1_000, startMicros: 0)
}

/// A process with everything read and nothing going on.
private func idle(_ pid: pid_t, _ family: ProcessFamily? = .app, _ kind: TaskKind = .application) -> ScoringMember {
    ScoringMember(identity: scoringIdentity(pid), family: family, kind: kind, age: 7_200, load: .quiet,
                  quietPresent: 900, keepsAwake: false, listens: false, foregroundJob: false, footprint: 50_000_000)
}

private func utility(bundleID: String = "com.apple.calculator",
                     path: String = "/System/Applications/Calculator.app", pid: pid_t = 10) -> ScoringTarget {
    let identity = AppIdentity(process: scoringIdentity(pid), bundleID: bundleID, bundlePath: path,
                               executablePath: path + "/Contents/MacOS/App", launchDate: Date(timeIntervalSince1970: 1_000))
    return ScoringTarget(members: [idle(pid)], name: "Hesap Makinesi", app: identity, inFront: false,
                         sinceForeground: 3_600)
}

private func lone(_ member: ScoringMember) -> ScoringTarget {
    ScoringTarget(members: [member], name: "süreç", inFront: false)
}

extension Verify {
    static func scoringTests() throws {
        let now = SuspendingClock.now
        func report(_ detector: Detector, _ verdict: Verdict, subject: pid_t? = nil, members: [pid_t] = [10],
                    resources: OpenResources? = nil, age: Int = 0) -> DetectorReport {
            DetectorReport(detector: detector, subject: subject.map(scoringIdentity),
                           members: Set(members.map(scoringIdentity)), verdict: verdict, resources: resources,
                           measuredAt: now - .seconds(age))
        }
        func tier(_ target: ScoringTarget, _ reports: [DetectorReport] = []) -> SuggestionTier {
            Scoring.assess(target, reports: reports, at: now).tier
        }
        func changed(_ change: (inout ScoringTarget) -> Void) -> ScoringTarget {
            var target = utility()
            change(&target)
            return target
        }
        func member(_ change: (inout ScoringMember) -> Void) -> ScoringTarget {
            changed { change(&$0.members[0]) }
        }
        func expect(_ cases: [(String, ScoringTarget)], _ wanted: SuggestionTier, _ message: String) throws {
            let wrong = cases.filter { tier($0.1) != wanted || Scoring.assess($0.1, reports: [], at: now).reason.isEmpty }
            try check(wrong.isEmpty, message + (wrong.isEmpty ? "" : " (\(wrong.map(\.0).joined(separator: ", ")))"))
        }

        try check(tier(utility()) == .safe, "a long quiet, unused passive tool with everything read is safe")
        try expect([
            ("in front", changed { $0.inFront = true }),
            ("protected", changed { $0.protection = "Korumalı uygulamalar listesinde." }),
            ("under session", changed { $0.underSession = true }),
            ("part of app", changed { $0.partOfApp = true }),
            ("managed by macOS", changed { $0.systemManaged = true }),
            ("young", member { $0.age = 599 }), ("age unread", member { $0.age = nil }),
            ("age negative", member { $0.age = -1 }), ("age not a number", member { $0.age = .nan }),
            ("busy", member { $0.load = .busy }), ("unobserved", member { $0.load = .unobserved }),
            ("keeps awake", member { $0.keepsAwake = true }),
            ("terminal job", member { $0.foregroundJob = true }),
            ("system service", member { $0.family = .systemService })
        ], .excluded, "every hard veto excludes even the safest kind of target")
        try check(Scoring.assess(changed { $0.protection = "Sistem bileşeni korunuyor."; $0.members[0].load = .busy },
                                 reports: [], at: now).reason == "Sistem bileşeni korunuyor.",
                  "protection is the reason that wins")
        try expect([
            ("front unknown", changed { $0.inFront = nil }),
            ("foreground history unread", changed { $0.sinceForeground = nil }),
            ("just used", changed { $0.sinceForeground = 599 }),
            ("history not finite", changed { $0.sinceForeground = .infinity }),
            ("quiet unread", member { $0.quietPresent = nil }), ("quiet short", member { $0.quietPresent = 299 }),
            ("quiet not finite", member { $0.quietPresent = .nan }),
            ("assertions unread", member { $0.keepsAwake = nil }), ("sockets unread", member { $0.listens = nil }),
            ("listening", member { $0.listens = true }), ("terminal unread", member { $0.foregroundJob = nil }),
            ("unidentified", member { $0.kind = .unknown }),
            ("has a helper", changed { $0.members.append(idle(11, .appHelper, .appHelper)) }),
            ("other app", utility(bundleID: "local.test.editor", path: "/Applications/Editor.app")),
            ("bundle id at another path", utility(path: "/Applications/Calculator.app"))
        ], .review, "missing, short or unknown evidence is never safe")

        let runtimes: [ScoringTarget] = [(ProcessFamily.python, TaskKind.script), (.node, .devServer),
                                         (.python, .notebook), (.mcpServer, .mcpServer), (.java, .script),
                                         (.matlab, .matlab), (.matlab, .matlabEngine), (.other, .unknown)]
            .map { lone(idle(10, $0.0, $0.1)) }
        try check(runtimes.allSatisfy { tier($0) == .review } && tier(lone(idle(10, nil, .unknown))) == .review,
                  "quiet runtimes, MATLAB, orphans and unidentified processes are only for review")
        let jobs: [TaskKind] = [.build, .test, .check, .packageInstall, .matlabBatch, .matlabWorker, .debugger]
        try check(jobs.allSatisfy { tier(lone(idle(10, .node, $0))) == .excluded },
                  "a job under way is excluded even while quiet")

        let python = lone(idle(10, .python, .script))
        try check(tier(python, [report(.runtime, .seemsWorking("meşgul"), subject: 10)]) == .excluded
                    && tier(python, [report(.runtime, .working("kurulum"), subject: 10, age: 600)]) == .excluded,
                  "a detector that saw work excludes, however old the report")
        try check(tier(utility(), [report(.chrome, .waiting("sessiz"))]) == .review,
                  "a detector's wait never makes a target safe")
        func said(_ detector: Detector, subject: pid_t?, age: Int) -> String {
            Scoring.assess(python, reports: [report(detector, .waiting("sessiz"), subject: subject, age: age)],
                           at: now).reason
        }
        try check([(Detector.runtime, pid_t(10)), (.chrome, nil)].allSatisfy { detector, subject in
            said(detector, subject: subject, age: 150) == "sessiz"
                && said(detector, subject: subject, age: 151) != "sessiz"
                && said(detector, subject: subject, age: 151).contains("eski")
        }, "a stale wait is not given as the reason; it reads as old and unknown")

        let session = lone(idle(10, .claudeCode, .claudeSession))
        func claude(_ verdict: Verdict, age: Int = 0) -> [DetectorReport] {
            [report(.claudeCode, verdict, subject: 10, age: age)]
        }
        try check(tier(session, claude(.waiting("bekliyor"))) == .review,
                  "a Claude Code session known to be idle is only for review")
        try check([claude(.seemsWorking("meşgul")), claude(.unknown("?")), claude(.waiting("bekliyor"), age: 151), []]
            .allSatisfy { tier(session, $0) == .excluded },
                  "a busy, unknown, stale or unreported Claude Code session is excluded")
        var holder = utility()
        holder.members.append(idle(11, .claudeCode, .claudeSession))
        var shell = lone(idle(10, .shell, .shell))
        shell.members.append(idle(11, .codex, .codex))
        try check(tier(holder) == .excluded && tier(shell) == .excluded && tier(lone(idle(10, .codex, .codex))) == .excluded,
                  "Codex, and whatever holds a Claude Code or Codex session, is excluded")

        let container = lone(idle(10, .container, .container))
        let parallels = utility(bundleID: "com.parallels.desktop.console", path: "/Applications/Parallels Desktop.app")
        func machines(_ detector: Detector, _ resources: OpenResources?, age: Int = 0) -> [DetectorReport] {
            [report(detector, .unknown("?"), resources: resources, age: age)]
        }
        for (target, detector) in [(container, Detector.docker), (parallels, .parallels)] {
            let held = [OpenResources(running: 1, paused: 0), OpenResources(running: 0, paused: 1),
                        OpenResources(running: 0, paused: nil), nil].map { machines(detector, $0) }
                + [machines(detector, OpenResources(running: 0, paused: 0), age: 151), []]
            try check(held.allSatisfy { tier(target, $0) == .excluded },
                      "\(detector.rawValue): running, paused, unknown, stale or unasked excludes")
            try check(tier(target, machines(detector, OpenResources(running: 0, paused: 0))) == .review,
                      "\(detector.rawValue): a fresh empty answer is still only for review")
        }
        try check(tier(lone(idle(10, .virtualMachine, .virtualMachine))) == .excluded
                    && tier(utility(bundleID: "com.utmapp.UTM", path: "/Applications/UTM.app")) == .excluded,
                  "a virtual machine nothing can ask about is excluded")

        var pair = lone(idle(10, .node, .devServer))
        pair.members.append(idle(11, .node, .script))
        try check(Scoring.assess(pair, reports: [], at: now).gainCeiling == 100_000_000,
                  "the gain ceiling is the footprint of the target and what it started")
        pair.members[1].footprint = nil
        try check(Scoring.assess(pair, reports: [], at: now).gainCeiling == nil
                    && Scoring.assess(lone(idle(10)), reports: [], at: now).safety > 0
                    && Scoring.assess(ScoringTarget(members: [], name: "yok"), reports: [], at: now).tier == .excluded,
                  "an unread footprint gives no gain, and an empty target is excluded")

        var large = lone(idle(20, .node, .devServer))
        large.members[0].footprint = 900_000_000
        var working = lone(idle(30, .node, .devServer))
        working.members[0].load = .busy
        let order = Scoring.ranked([working, python, large, utility()], reports: [], at: now)
        try check(order.map(\.target.members[0].identity.pid) == [10, 20, 10, 30]
                    && order.map(\.assessment.tier) == [.safe, .review, .review, .excluded],
                  "safe comes first, then safety times gain, then what is excluded")
    }

    /// The collector over synthetic processes: what hangs on a session, a protection or an old reading.
    static func scoringCollectionTests() throws {
        let now = SuspendingClock.now
        func record(_ pid: pid_t, _ parent: pid_t, _ path: String, terminal: TerminalState = .detached,
                    started: UInt64 = 1_000) -> ProcessRecord {
            var record = ProcessRecord(identity: ProcessIdentity(pid: pid, uid: getuid(), startSeconds: started, startMicros: 0),
                                       parent: parent, flags: 0, path: path, name: (path as NSString).lastPathComponent,
                                       counters: ProcessCounters(footprint: 100, cpu: 0, diskRead: 0, diskWrite: 0))
            record.terminal = terminal
            return record
        }
        let list = [
            record(900_001, 1, "/opt/bin/claude"),
            record(900_002, 900_001, "/usr/local/bin/node"),
            record(900_003, 1, "/usr/local/bin/python3"),
            record(900_004, 1, "/usr/local/bin/codex"),
            record(900_005, 900_004, "/usr/local/bin/ruby"),
            record(900_006, 1, "/usr/local/bin/python3", terminal: .attached(device: 1, foreground: true)),
            record(900_007, 1, "/usr/local/bin/python3"),
            record(900_008, 1, "/usr/libexec/something"),
            record(900_009, 1, "/usr/local/bin/python3"),
            record(900_010, 1, "/usr/local/bin/ruby"),
            record(900_011, 900_010, "/usr/libexec/helper"),
            record(900_012, 1, "/Applications/Gone.app/Contents/PlugIns/Widget.appex/Contents/MacOS/Widget"),
            record(900_013, 1, "/Applications/Gone.app/Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker"),
            record(900_014, 1, "/Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A/DeviceFS")
        ]
        let records = Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0) })
        let ledger = ActivityLedger(hasExited: { _ in false })
        ledger.observe(list, at: now - .seconds(60), present: true)
        ledger.observe(list, at: now, present: true)
        var sources = TaskDetectors.Environment()
        sources.info = { identity in
            guard identity.pid == 900_009 else { return nil }
            var info = ProcessIdentityInfo(family: .python, kind: .script, taskName: Claim("Python betiği", .likely))
            info.launcher = Claim(Launcher(name: "Claude Code", pid: 900_001), .likely)
            return info
        }
        sources.activity = { ledger.activity(for: $0) }
        sources.signals = { identity in
            // 900_007 was last read long ago.
            ProcessSignals(measuredAt: identity.pid == 900_007 ? now - .seconds(151) : now, assertions: [],
                           descriptors: nil, listening: [], terminal: nil)
        }
        sources.date = { Date(timeIntervalSince1970: 10_000) }
        let targets = Scoring.targets(records: records, apps: [], frontmost: nil, held: nil, history: nil,
                                      userProtected: [], ledger: ProtectionLedger(responsible: { _ in nil }),
                                      sources: sources, at: now)
        func target(_ pid: pid_t) -> ScoringTarget? { targets.first { $0.members.first?.identity.pid == pid } }
        func tier(_ pid: pid_t) -> SuggestionTier? {
            target(pid).map { Scoring.assess($0, reports: [], at: now).tier }
        }
        try check(targets.count == list.count && target(900_001)?.members.count == 2,
                  "each process is one target that carries what it started")
        try check(tier(900_002) == .excluded && target(900_002)?.underSession == true
                    && target(900_009)?.underSession == true && tier(900_001) == .excluded,
                  "below or launched by a live Claude Code is excluded, and so is the unreported session")
        try check(tier(900_004) == .excluded && tier(900_005) == .excluded && target(900_005)?.protection != nil,
                  "the existing Codex protection wins")
        try check(tier(900_010) == .excluded && target(900_010)?.protection != nil,
                  "a protected process below a target protects the target")
        try check([900_012, 900_013, 900_014].allSatisfy { tier($0) == .excluded && target($0)?.systemManaged == true }
                    && target(900_003)?.systemManaged == false,
                  "app extensions, XPC services and Apple developer components are excluded with no app open")
        try check(tier(900_006) == .excluded && tier(900_008) == .excluded,
                  "a terminal's foreground job and a system path are excluded")
        try check(target(900_007)?.members[0].listens == nil && target(900_007)?.members[0].keepsAwake == nil
                    && target(900_003)?.members[0].listens == false,
                  "an old signal reading counts as not read")
        try check(target(900_003)?.members[0].load == .quiet && tier(900_003) == .review,
                  "a quiet orphaned script is for review, not safe")
    }

    static func preferenceScoringTests() throws {
        let now = SuspendingClock.now
        func assess(_ target: ScoringTarget, _ preferences: ScoringPreferences = ScoringPreferences(),
                    _ reports: [DetectorReport] = []) -> Assessment {
            Scoring.assess(target, reports: reports, preferences: preferences, at: now)
        }
        let calculator = PreferenceSubject.app("com.apple.calculator")!
        let runtimes = PreferenceSubject.detector(.runtime)

        try check(assess(utility()).tier == .safe
                    && assess(utility(), ScoringPreferences(never: [calculator])).tier == .excluded
                    && assess(utility(), ScoringPreferences(snoozed: [calculator])).tier == .excluded,
                  "never suggest and snooze each exclude even the safest target")
        var guarded = utility()
        guarded.protection = "Korumalı uygulamalar listesinde."
        try check(assess(guarded, ScoringPreferences(never: [calculator])).reason == guarded.protection,
                  "protection still speaks first")

        var script = lone(idle(10, .python, .script))
        let report = DetectorReport(detector: .runtime, subject: scoringIdentity(10), members: [scoringIdentity(10)],
                                    verdict: .waiting("sessiz"), resources: nil, measuredAt: now)
        let ruledOut = ScoringPreferences(never: [runtimes])
        try check(assess(script, ScoringPreferences(), [report]).tier == .review
                    && assess(script, ruledOut, [report]).tier == .excluded,
                  "a detector class can be ruled out through its report")
        script.subjects = [runtimes]
        try check(assess(script, ruledOut).tier == .excluded, "and by the class alone when there is no report")

        let unreadable = assess(utility(), ScoringPreferences(readable: false))
        try check(unreadable.tier == .review && unreadable.reason.contains("okunamadı"),
                  "with preferences that cannot be read nothing is safe")

        /// Quiet for so long, and this big; never safe.
        func review(_ pid: pid_t, quiet: Double, megabytes: UInt64, _ subjects: Set<PreferenceSubject> = []) -> ScoringTarget {
            var member = idle(pid, .node, .devServer)
            member.quietPresent = quiet
            member.footprint = megabytes * 1_048_576
            var target = lone(member)
            target.subjects = subjects
            return target
        }
        var unmeasured = review(40, quiet: 1_800, megabytes: 1)
        unmeasured.members[0].footprint = nil
        var busy = review(50, quiet: 900, megabytes: 100_000)
        busy.members[0].load = .busy
        let targets = [review(20, quiet: 1_800, megabytes: 100), review(30, quiet: 900, megabytes: 130),
                       unmeasured, busy, utility()]
        func order(_ pressure: Pressure?, _ preferences: ScoringPreferences = ScoringPreferences()) -> [pid_t] {
            Scoring.ranked(targets, reports: [], preferences: preferences, pressure: pressure, at: now)
                .map { $0.target.members[0].identity.pid }
        }
        try check(order(.normal) == [10, 20, 30, 40, 50] && order(nil) == order(.normal),
                  "without pressure, or with it unknown, safety counts in full")
        try check(order(.warning) == [10, 30, 20, 40, 50] && order(.critical) == order(.warning),
                  "under pressure the larger one moves up, and no tier changes")
        let tiers = [Pressure.normal, .warning, .critical].map { pressure in
            Scoring.ranked(targets, reports: [], pressure: pressure, at: now)
                .sorted { $0.target.members[0].identity.pid < $1.target.members[0].identity.pid }
                .map(\.assessment.tier)
        }
        try check(tiers[0] == [.safe, .review, .review, .review, .excluded] && Set(tiers).count == 1,
                  "pressure never raises a tier")
        var turnedDown = targets
        turnedDown[0].subjects = [runtimes]
        let after = Scoring.ranked(turnedDown, reports: [],
                                   preferences: ScoringPreferences(dismissals: [runtimes: 2]), at: now)
        try check(after.map { $0.target.members[0].identity.pid } == [10, 30, 20, 40, 50]
                    && after.map(\.assessment.tier) == [.safe, .review, .review, .review, .excluded],
                  "what was turned down before moves down within its tier only")

        // Collection: what a preference or the protected list reaches.
        func record(_ pid: pid_t, _ path: String) -> ProcessRecord {
            var record = ProcessRecord(identity: ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 1_000, startMicros: 0),
                                       parent: 1, flags: 0, path: path, name: (path as NSString).lastPathComponent,
                                       counters: ProcessCounters(footprint: 100, cpu: 0, diskRead: 0, diskWrite: 0))
            record.terminal = .detached
            return record
        }
        let list = [record(920_001, "/Applications/Gone.app/Contents/MacOS/Gone"),
                    record(920_002, "/usr/local/bin/python3")]
        var sources = TaskDetectors.Environment()
        sources.info = { identity in
            var info = ProcessIdentityInfo(family: identity.pid == 920_001 ? .app : .python, kind: .script,
                                           taskName: Claim("x", .likely))
            if identity.pid == 920_001 { info.bundleID = "local.test.Gone" }
            return info
        }
        sources.activity = { _ in nil }
        sources.signals = { _ in nil }
        sources.date = { Date(timeIntervalSince1970: 10_000) }
        func collect(_ protected: Set<String>) -> [ScoringTarget] {
            Scoring.targets(records: Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0) }), apps: [],
                            frontmost: nil, held: nil, history: nil, userProtected: protected,
                            ledger: ProtectionLedger(responsible: { _ in nil }), sources: sources, at: now)
                .sorted { $0.members[0].identity.pid < $1.members[0].identity.pid }
        }
        let plain = collect([])
        try check(plain.map(\.subjects) == [[PreferenceSubject.app("local.test.gone")!], [runtimes]]
                    && plain.allSatisfy { $0.protection == nil },
                  "a collected process is named by its app's bundle ID and its class")
        let kept = collect(["local.test.Gone"])
        try check(kept[0].protection == "Korumalı uygulamalar listesinde." && kept[1].protection == nil,
                  "a protected app's leftover process is protected in scoring")
    }

    static func growthTrendTests() throws {
        let start = SuspendingClock.now
        let wall = ContinuousClock.now
        func at(_ minute: Int) -> SuspendingClock.Instant { start + .seconds(minute * 60) }
        func bytes(_ megabytes: Double) -> UInt64 { UInt64(megabytes * 1_048_576) }
        /// nil: its counters could not be read.
        func record(_ pid: pid_t, _ megabytes: Double?, started: UInt64 = 1_000) -> ProcessRecord {
            var record = ProcessRecord(
                identity: ProcessIdentity(pid: pid, uid: getuid(), startSeconds: started, startMicros: 0),
                parent: 1, flags: 0, path: "/usr/local/bin/python3", name: "python3",
                counters: megabytes.map { ProcessCounters(footprint: bytes($0), cpu: 0, diskRead: 0, diskWrite: 0) })
            record.terminal = .detached
            return record
        }
        func observe(_ ledger: ActivityLedger, _ records: [ProcessRecord], _ minute: Int, slept: Int = 0) {
            ledger.observe(records, at: at(minute), wall: wall + .seconds(minute * 60 + slept), present: true)
        }
        /// Megabytes along straight lines between the corners, level before the first and after the last.
        func path(_ corners: (minute: Int, level: Double)...) -> (Int) -> Double? {
            { minute in
                guard let next = corners.firstIndex(where: { $0.minute >= minute }) else { return corners.last?.level }
                guard next > 0 else { return corners[0].level }
                let a = corners[next - 1], b = corners[next]
                return a.level + (b.level - a.level) * Double(minute - a.minute) / Double(b.minute - a.minute)
            }
        }
        typealias Reading = (growth: (rise: UInt64, seconds: Double)?, trend: FootprintTrend)
        /// One process through a ledger, judged at every reading. It is first seen at minute -10, so
        /// that minute 0 is the first point kept.
        func follow(to last: Int, every step: Int = 1, _ level: (Int) -> Double?) -> [Int: Reading] {
            let ledger = ActivityLedger(hasExited: { _ in false })
            var readings: [Int: Reading] = [:]
            for minute in stride(from: -10, through: last, by: step) {
                let record = record(10, level(minute))
                observe(ledger, [record], minute)
                let trend = ledger.activity(for: record.identity)!.trend
                readings[minute] = (trend.growth(current: record.counters?.footprint, at: at(minute)), trend)
            }
            return readings
        }
        func marked(_ readings: [Int: Reading]) -> [Int] { readings.filter { $0.value.growth != nil }.keys.sorted() }

        let steady = follow(to: 60, path((0, 500), (60, 980)))
        try check(steady[25]?.growth == nil && steady[35]?.growth?.rise == bytes(280)
                    && steady[60]?.growth?.rise == bytes(480) && steady[60]?.growth?.seconds == 3_600
                    && marked(steady) == Array(32...60),
                  "growth: a steady rise is marked after half an hour, measured from the oldest point")
        try check(steady[35]?.trend.growth(current: bytes(850), at: at(45)) != nil
                    && steady[35]?.trend.growth(current: bytes(850), at: at(46)) == nil,
                  "growth: a series without a point for over 10 minutes is not judged")
        try check(marked(follow(to: 120, path((-10, 0), (-1, 2_048)))).isEmpty,
                  "growth: what a process takes in its first 10 minutes does not count")
        let small = follow(to: 120, path((-10, 30), (120, 60)))
        try check(marked(small).isEmpty && small.values.allSatisfy { $0.trend.points.isEmpty },
                  "growth: a small process is not tracked at all")
        try check(marked(follow(to: 120, path((21, 500), (22, 1_524)))).isEmpty, "growth: one jump is not growth")
        try check(marked(follow(to: 120, path((0, 500), (39, 578), (40, 1_604), (120, 1_764)))).isEmpty,
                  "growth: nor is one jump on top of a slow rise")
        try check(marked(follow(to: 60, path((9, 500), (10, 650), (29, 650), (30, 800), (49, 800), (50, 950)))).isEmpty,
                  "growth: a few steps with level stretches between them are not a steady rise")
        try check(marked(follow(to: 60, path((0, 20_480), (60, 20_960)))).isEmpty,
                  "growth: a steady rise that is small for the process is not marked")
        try check(marked(follow(to: 120, path((0, 500), (40, 820)))) == Array(32...49),
                  "growth: a rise that has stopped is no longer marked")

        let dropped = follow(to: 71, path((0, 500), (30, 800), (31, 700), (71, 2_300)))
        try check(dropped[31]?.trend.points.count == 1 && dropped[31]?.trend.points.first?.at == at(31)
                    && dropped[31]?.trend.points.first?.bytes == bytes(700) && dropped[31]?.trend.ceiling == bytes(800)
                    && marked(dropped) == [30] + Array(61...71),
                  "growth: letting memory go starts the series over from that reading")
        let dipped = follow(to: 31, path((0, 500), (30, 800), (31, 740)))
        try check(dipped[31]?.trend.points.count == 7 && dipped[31]?.trend.ceiling == nil,
                  "growth: a dip within the margin does not")
        try check(marked(follow(to: 240, path((30, 2_048), (31, 1_433.6), (76, 2_099.2)))).isEmpty,
                  "growth: filling up again to the old level is not growth")
        let passed = follow(to: 91, path((30, 2_048), (31, 1_433.6), (76, 2_048), (91, 2_457.6)))
        try check(marked(passed) == Array(84...91)
                    && passed[91]?.growth?.rise == bytes(2_457.6) - bytes(1_433.6),
                  "growth: past the old level and its margin it is, measured from the bottom")
        let long = follow(to: 151, path((30, 3_072), (31, 1_024), (151, 1_744)))
        try check(long[95]?.trend.ceiling == bytes(3_072) && long[96]?.trend.ceiling == nil
                    && marked(long) == Array(96...151),
                  "growth: the old level is forgotten once the series no longer reaches back to the release")
        let twice = follow(to: 60, path((30, 3_072), (31, 2_048), (50, 2_048), (51, 1_024)))
        try check(twice[60]?.trend.ceiling == bytes(3_072) && twice[60]?.trend.points.first?.at == at(51),
                  "growth: after two releases the higher level stays")

        let released = path((10, 2_048), (11, 1_024))
        let gap = follow(to: 42) { 32...41 ~= $0 ? nil : released($0) }
        let bridged = follow(to: 41) { 32...40 ~= $0 ? nil : released($0) }
        try check(gap[41]?.trend.ceiling != nil && gap[42]?.trend.points.count == 1 && gap[42]?.trend.ceiling == nil,
                  "growth: more than 10 minutes without a point start the series over")
        try check(bridged[41]?.trend.points.count == 6 && bridged[41]?.trend.ceiling != nil,
                  "growth: 10 minutes without one do not")
        let unread = follow(to: 60) { $0 == 35 ? nil : 500 + 8 * Double($0) }
        try check(unread[35]?.trend.points.count == 7 && unread[36]?.trend.points.count == 8
                    && marked(unread) == Array(32...34) + Array(36...60),
                  "growth: an unread counter adds no point and does not break the series")
        let hours = follow(to: 170, path((-10, 500), (170, 5_000)))
        let sparse = follow(to: 170, every: 8, path((-10, 500), (170, 5_000)))
        try check(hours.values.map(\.trend.points.count).max() == 13 && sparse.allSatisfy { minute, reading in
            reading.trend.points.allSatisfy { $0.at.duration(to: at(minute)) <= .seconds(3_900) }
        }, "growth: at most 13 points are kept, none older than 65 minutes")

        let sleeper = ActivityLedger(hasExited: { _ in false })
        for minute in -10...20 { observe(sleeper, [10, 11].map { record($0, released(minute)) }, minute) }
        func trend(_ pid: pid_t) -> FootprintTrend? { sleeper.activity(for: record(pid, nil).identity)?.trend }
        observe(sleeper, [record(10, 1_024)], 21, slept: 59)
        try check(trend(10)?.points.count == 3 && trend(11)?.points.count == 2 && trend(11)?.ceiling != nil,
                  "growth: less than a minute asleep keeps the series")
        observe(sleeper, [record(10, 1_024)], 22, slept: 59 + 7_200)
        try check(trend(10)?.points.count == 1 && trend(10)?.points.first?.at == at(22) && trend(10)?.ceiling == nil
                    && trend(11)?.points.isEmpty == true && trend(11)?.ceiling == nil,
                  "growth: after a sleep every series starts over")

        var exited: Set<ProcessIdentity> = []
        let reused = ActivityLedger(hasExited: { exited.contains($0) })
        for minute in -10...40 { observe(reused, [record(10, 500 + 8 * Double(minute))], minute) }
        let old = record(10, nil).identity, successor = record(10, 900, started: 2_000)
        let tracked = reused.activity(for: old)?.trend.points.count
        exited = [old]
        observe(reused, [successor], 41)
        try check(tracked == 9 && reused.activity(for: old) == nil && reused.count == 1
                    && reused.activity(for: successor.identity)?.trend.points.isEmpty == true,
                  "growth: a reused PID inherits no points and the exited process is let go")

        let full = ActivityLedger(hasExited: { exited.contains($0) })
        let crowd = (0..<FootprintTrend.limit).map { record(1_000 + pid_t($0), 100) }
        func isTracked(_ record: ProcessRecord) -> Bool {
            full.activity(for: record.identity)?.trend.points.isEmpty == false
        }
        let late = record(9_000, 100)
        observe(full, crowd + [record(9_000, 30)], -10)
        observe(full, crowd + [record(9_000, 30)], 0)
        observe(full, crowd + [late], 1)
        try check(crowd.allSatisfy(isTracked) && !isTracked(late), "growth: a full ledger starts no further series")
        exited = [crowd[0].identity]
        observe(full, crowd.dropFirst() + [late], 2)
        observe(full, crowd.dropFirst() + [late], 3)
        try check(isTracked(late) && crowd.dropFirst().allSatisfy(isTracked),
                  "growth: an exit makes room for another series")

        // Two processes alike in all but their growth are judged alike.
        let ledger = ActivityLedger(hasExited: { _ in false })
        var pair: [ProcessRecord] = []
        for minute in -10...60 {
            pair = [record(920_011, 500 + 8 * Double(minute)), record(920_012, 500)]
            observe(ledger, pair, minute)
        }
        let growths = pair.map {
            ledger.activity(for: $0.identity)?.trend.growth(current: $0.counters?.footprint, at: at(60))?.rise
        }
        var sources = TaskDetectors.Environment()
        sources.info = { _ in ProcessIdentityInfo(family: .python, kind: .script, taskName: Claim("x", .likely)) }
        sources.activity = { ledger.activity(for: $0) }
        sources.signals = { _ in
            ProcessSignals(measuredAt: at(60), assertions: [], descriptors: nil, listening: [], terminal: nil)
        }
        sources.date = { Date(timeIntervalSince1970: 10_000) }
        let targets = Scoring.targets(records: Dictionary(uniqueKeysWithValues: pair.map { ($0.identity.pid, $0) }),
                                      apps: [], frontmost: nil, held: nil, history: nil, userProtected: [],
                                      ledger: ProtectionLedger(responsible: { _ in nil }), sources: sources, at: at(60))
        let judged = Scoring.ranked(targets, reports: [], at: at(60)).map(\.assessment)
        try check(growths == [bytes(480), nil] && judged.count == 2 && judged.allSatisfy { $0.tier == .review }
                    && judged[0].reason == judged[1].reason && judged[0].safety == judged[1].safety,
                  "growth: tier, reason and safety do not depend on it")
    }

    /// The name a bundle declares for itself, when it is safe to show.
    static func declaredAppName(_ bundle: String, _ paths: PathGuard) -> String? {
        paths.resolve(bundle + "/Contents/Info.plist").flatMap { NSDictionary(contentsOfFile: $0) }
            .flatMap { Redaction.name(($0["CFBundleDisplayName"] ?? $0["CFBundleName"]) as? String) }
    }

    /// How the dump and the watch log call a target.
    static func targetLabel(_ target: ScoringTarget, appName: (String) -> String?) -> String {
        let root = target.members.first
        let pid = root.map { "PID \($0.identity.pid)" } ?? "PID ?"
        return target.app.map { "uygulama \(appName($0.bundlePath) ?? "(adı gösterilmiyor)") \(pid)" }
            ?? "süreç \(root?.family?.rawValue ?? "belirlenemedi")/\(root?.kind ?? .unknown) \(pid)"
    }

    static func gainText(_ gain: UInt64?) -> String {
        gain.map { "en fazla " + SessionMemory.megabytes($0) } ?? "kazanım bilinmiyor"
    }

    /// Everything the dump prints about targets. A process is only ever called by its family and class:
    /// its task name can come from its command line. An app is called what its bundle declares.
    static func suggestionReport(_ ranked: [(target: ScoringTarget, assessment: Assessment)], frontmost: String?,
                                 protected: Int, appName: (String) -> String?) -> [String] {
        let unnamed = "(adı gösterilmiyor)"
        func line(_ item: (target: ScoringTarget, assessment: Assessment)) -> String {
            let label = targetLabel(item.target, appName: appName)
            let gain = gainText(item.assessment.gainCeiling)
            return "\(label) \(gain), S=\(String(format: "%.2f", item.assessment.safety)) · \(item.assessment.reason)"
        }
        var lines = [
            "Gölge döküm: öneriler hiçbir şeyi kapatmaz. Kazanım üst sınırdır, garanti değildir.",
            "Güvenli katman 5 dk sessizlik ve ön plan geçmişi ister; bir dakikalık bu gözlemde ikisi de yoktur.",
            "Ön plandaki uygulama: \(frontmost.map { appName($0) ?? unnamed } ?? "bilinmiyor"), "
                + "kullanıcı korumasındaki uygulama sayısı: \(protected)"
        ]
        for tier in SuggestionTier.allCases {
            let group = ranked.filter { $0.assessment.tier == tier }
            lines.append("\n\(tier.title): \(group.count)")
            if tier == .excluded {
                for (reason, same) in Dictionary(grouping: group, by: \.assessment.reason)
                    .sorted(by: { $0.value.count > $1.value.count }) { lines.append("  \(same.count) · \(reason)") }
                lines.append("  Öneri dışı uygulamalar:")
                lines += group.filter { $0.target.app != nil }.map { "    " + line($0) }
            } else {
                lines += group.map { "  " + line($0) }
            }
        }
        return lines
    }

    /// Command lines carrying a marker go through identification, detectors, collector and dump. The
    /// marker is not secret-like, so redaction keeps it in names: the dump itself has to leave it out.
    static func suggestionPrivacyTests() throws {
        let marker = "gizlimusteri"
        let temporary = NSTemporaryDirectory() + "s\(UInt32.random(in: 0...0xFF_FFFF))"
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
        let home = realpath(temporary, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? temporary
        defer { try? FileManager.default.removeItem(atPath: home) }
        func bundle(_ folder: String, _ declared: String) throws -> String {
            let path = home + "/" + folder + ".app"
            try FileManager.default.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            try (["CFBundleName": declared] as NSDictionary).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
            return path
        }
        try FileManager.default.createDirectory(atPath: home + "/\(marker)-proje/.git", withIntermediateDirectories: true)

        let commands: [(String, [String])] = [
            ("/usr/local/bin/python3", ["/work/\(marker)-rapor.py"]),
            ("/usr/local/bin/python3", ["-m", "\(marker)_modul"]),
            ("/usr/local/bin/node", ["/work/\(marker).js"]),
            ("/usr/local/bin/node", ["/work/mcp-server-\(marker)"]),
            ("/usr/local/bin/python3", ["-m", "http.server", "--directory", "/work/\(marker)"])
        ]
        let list = commands.enumerated().map { index, command in
            var record = ProcessRecord(identity: scoringIdentity(pid_t(910_001 + index)), parent: 1, flags: 0,
                                       path: command.0, name: (command.0 as NSString).lastPathComponent,
                                       counters: ProcessCounters(footprint: 100, cpu: 0, diskRead: 0, diskWrite: 0))
            record.terminal = .detached
            return record
        }
        let records = Dictionary(uniqueKeysWithValues: list.map { ($0.identity.pid, $0) })

        var identification = IdentityEngine.Environment()
        identification.arguments = { pid, _ in
            let command = commands[Int(pid) - 910_001]
            return [command.0] + command.1
        }
        identification.workingDirectory = { _ in home + "/\(marker)-proje" }
        identification.identity = { records[$0]?.identity }
        identification.hasExited = { _ in false }
        identification.ports = { _ in nil }
        identification.responsible = { _ in nil }
        identification.access = { .standard }
        let engine = IdentityEngine(home: home, environment: identification)
        engine.observe(list)

        let now = SuspendingClock.now
        let ledger = ActivityLedger(hasExited: { _ in false })
        ledger.observe(list, at: now - .seconds(60), present: true)
        ledger.observe(list, at: now, present: true)
        var sources = TaskDetectors.Environment()
        sources.info = { engine.info(for: $0) }
        sources.activity = { ledger.activity(for: $0) }
        sources.signals = { _ in ProcessSignals(measuredAt: now, assertions: [], descriptors: nil, listening: [], terminal: nil) }
        sources.responsible = { _ in nil }
        sources.date = { Date(timeIntervalSince1970: 10_000) }
        let reports = TaskDetectors(home: home, environment: sources).observe(list, at: now)
        var targets = Scoring.targets(records: records, apps: [], frontmost: nil, held: nil, history: nil,
                                      userProtected: [], ledger: ProtectionLedger(responsible: { _ in nil }),
                                      sources: sources, at: now)
        try check(targets.filter { $0.name.contains(marker) }.count >= 3,
                  "identification really does take task names from the command line")

        let unsafe = try bundle("\(marker)-klasor", "a=b \(marker)")
        var named = utility(path: try bundle("Duzgun", "Düzgün Uygulama"))
        let unnamed = utility(bundleID: "local.test.b", path: unsafe, pid: 12)
        named.host = marker
        var hosted = lone(idle(13, .other, .unknown))
        hosted.host = marker
        targets += [named, unnamed, hosted]
        let paths = PathGuard(home: home)
        let report = suggestionReport(Scoring.ranked(targets, reports: reports, at: now), frontmost: unsafe,
                                      protected: 0) { declaredAppName($0, paths) }
        try check(!report.contains { $0.contains(marker) || $0.contains(home) },
                  "no dump line carries anything from a command line, a path, a folder or a host name")
        try check(report.contains { $0.contains("uygulama Düzgün Uygulama PID 10") }
                    && report.contains { $0.contains("uygulama (adı gösterilmiyor) PID 12") }
                    && report.contains { $0.contains("süreç python/script PID 910001") },
                  "the dump names apps only by a safe declared name and processes by family and class")
    }

    /// Shadow mode: what would be suggested on this Mac after a minute of watching. Nothing is closed.
    /// Family, class, PID and fixed reasons only, and the names app bundles declare.
    @MainActor
    static func suggestionDump() async throws {
        var identity = IdentityEngine.Environment()
        identity.access = { .standard }
        let engine = IdentityEngine(environment: identity)
        var environment = TaskDetectors.Environment()
        environment.info = { engine.info(for: $0) }
        let detectors = TaskDetectors(environment: environment)
        var records: [pid_t: ProcessRecord] = [:]
        var reports: [DetectorReport] = []
        for round in 0..<2 {
            if round > 0 { try await Task.sleep(for: .seconds(61)) }
            records = ProcessRecord.collect()
            ActivityLedger.shared.observe(records.values, present: UserPresence.current())
            SignalLedger.shared.observe(records.values)
            engine.observe(records.values)
            reports = detectors.observe(records.values)
        }
        // The app's own list of protected apps, read only.
        let protected = UserDefaults(suiteName: "local.maligunes.Memory")?.dictionary(forKey: "protectedApps") ?? [:]
        // Read only: the dump never writes the preference file.
        let preferences = PreferenceStore(file: PreferenceStore.defaultFile).scoring()
        let pressure = SystemMemory.collect(fallbackPressure: nil).pressure
        let clock = ContinuousClock()
        var ranked: [(target: ScoringTarget, assessment: Assessment)] = []
        let cost = clock.measure {
            let targets = Scoring.targets(
                records: records, apps: NSWorkspace.shared.runningApplications.compactMap(WorkspaceApp.init),
                frontmost: NSWorkspace.shared.frontmostApplication.flatMap(ForegroundKey.init), held: nil,
                history: nil, userProtected: Set(protected.keys), sources: environment)
            ranked = Scoring.ranked(targets, reports: reports, preferences: preferences, pressure: pressure)
        }
        let paths = PathGuard(home: FileManager.default.homeDirectoryForCurrentUser.path)
        let front = NSWorkspace.shared.frontmostApplication?.bundleURL?.path
        suggestionReport(ranked, frontmost: front, protected: protected.count) { declaredAppName($0, paths) }
            .forEach { print($0) }
        print("\nCOST scoring=\(cost) targets=\(ranked.count)")
    }
}
