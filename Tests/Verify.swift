import AppKit
import Foundation

struct VerificationFailure: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw VerificationFailure(description: message) }
    print("PASS \(message)")
}

@main
struct Verify {
    @MainActor
    static func main() async {
        do {
            if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--measure",
               let pid = pid_t(CommandLine.arguments[2]), let seconds = Int(CommandLine.arguments[3]),
               seconds >= 5 {
                try await measure(pid: pid, seconds: seconds)
            } else if CommandLine.arguments.dropFirst().first == "--sample" {
                for _ in 0..<500 {
                    let sample = SystemMemory.collect(fallbackPressure: nil)
                    print("SAMPLE \(Date().timeIntervalSince1970) \(sample.used ?? 0) \(sample.compressed ?? 0) \(sample.swap ?? 0) \(sample.pressure?.rawValue ?? 0)")
                    fflush(stdout)
                    try await Task.sleep(for: .milliseconds(180))
                }
            } else if CommandLine.arguments.dropFirst().first == "--discover" {
                discover()
            } else if CommandLine.arguments.dropFirst().first == "--identify" {
                identityCoverage()
            } else if CommandLine.arguments.dropFirst().first == "--detect" {
                try await detectorCoverage()
            } else if CommandLine.arguments.dropFirst().first == "--suggest" {
                try await suggestionDump()
            } else if CommandLine.arguments.dropFirst().first == "--watch" {
                guard CommandLine.arguments.count == 3, let minutes = Int(CommandLine.arguments[2]),
                      1...10_080 ~= minutes else {
                    throw VerificationFailure(description: "kullanım: --watch <dakika, 1-10080>")
                }
                try await watch(minutes: minutes)
            } else if CommandLine.arguments.dropFirst().first == "--sessions" {
                try await sessionDump()
            } else if CommandLine.arguments.dropFirst().first == "--idle" {
                // A stand-in process for tests: it only waits, then leaves by itself.
                try await Task.sleep(for: .seconds(20))
            } else {
                guard CommandLine.arguments.count == 2 else { throw VerificationFailure(description: "fixture URL required") }
                try modelTests()
                try menuStatusTests()
                try cpuUnitTests()
                try activityTests()
                try subtreeTests()
                try await forkTests()
                try signalUnitTests()
                try await signalLiveTests()
                try identityRedactionTests()
                try identityFamilyTests()
                try identityCacheTests()
                try identitySourceTests()
                try identityAccessTests()
                try identityGuardTests()
                try await identityLiveTests()
                try detectorSessionTests()
                try detectorProductTests()
                try detectorRuntimeTests()
                try detectorQueryTests()
                try detectorDockerSocketTests()
                try await detectorLiveTests()
                try scoringTests()
                try scoringCollectionTests()
                try suggestionPrivacyTests()
                try sessionModelTests()
                try sessionPartitionTests()
                try sessionStateTests()
                try sessionPrivacyTests()
                try sessionDetailTests()
                try desktopSessionGuardTests()
                try await desktopSessionSignalTests()
                try preferenceStoreTests()
                try preferenceResetTests()
                try preferenceConcurrencyTests()
                try preferenceRevalidationTests()
                try preferenceFileSafetyTests()
                try preferenceLockTests()
                try preferenceDurabilityTests()
                try nameKeyTests()
                try preferenceScoringTests()
                try growthTrendTests()
                try panelMappingTests()
                try panelFoldTests()
                try panelHistoryTests()
                try await panelStateTests()
                try await panelRecheckTests()
                try panelWatchTests()
                try panelSessionFigureTests()
                try panelSummaryTests()
                try panelGrowthTests()
                try await panelLeftoverTests()
                try panelVersionTests()
                try watchLogTests()
                try watchGapTests()
                try await applicationTests(URL(fileURLWithPath: CommandLine.arguments[1]))
                try await standaloneTests()
            }
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(1)
        }
    }

    static func modelTests() throws {
        func identity(_ pid: pid_t, _ seconds: UInt64 = 100) -> ProcessIdentity {
            ProcessIdentity(pid: pid, uid: getuid(), startSeconds: seconds, startMicros: 0)
        }
        func app(_ pid: pid_t, _ bundleID: String, _ path: String) -> AppIdentity {
            AppIdentity(process: identity(pid), bundleID: bundleID, bundlePath: path,
                        executablePath: path + "/Contents/MacOS/App", launchDate: Date(timeIntervalSince1970: 100))
        }
        func record(_ pid: pid_t, _ parent: pid_t, _ path: String, _ seconds: UInt64 = 100) -> ProcessRecord {
            ProcessRecord(identity: identity(pid, seconds), parent: parent, flags: 0, path: path, name: "App",
                          counters: ProcessCounters(footprint: 100, cpu: 10, diskRead: 0, diskWrite: 0))
        }

        let a = app(200, "local.test.a", "/Applications/A.app")
        let b = app(201, "local.test.b", "/Applications/B.app")
        let records = [
            200: record(200, 1, a.executablePath),
            201: record(201, 1, b.executablePath),
            202: record(202, 200, "/bin/sleep", 101),
            203: record(203, 1, b.bundlePath + "/Contents/XPC/Worker", 102),
            204: record(204, 200, b.bundlePath + "/Contents/XPC/Worker", 102),
            205: record(205, 200, "/bin/sleep", 99),
            206: record(206, 202, a.bundlePath + "/Contents/XPC/Worker", 102)
        ] as [pid_t: ProcessRecord]
        let grouped = ProcessGroups.assign(records: records, roots: [AppRoot(identity: a), AppRoot(identity: b)])
        try check(Set(grouped.groups[200, default: []].map(\.identity.pid)) == [200, 202, 206],
                  "parentage, nested ancestry and bundle ownership count each PID once")
        try check(Set(grouped.groups[201, default: []].map(\.identity.pid)) == [201, 203],
                  "bundle path links a reparented helper")
        try check(Set(grouped.unassigned.map(\.identity.pid)) == [204, 205],
                  "conflicting signals and reused-parent timing stay unassigned")

        let calculator = app(300, "com.apple.calculator", "/System/Applications/Calculator.app")
        let calc = record(300, 1, calculator.executablePath)
        let prior = [calc.identity: calc.counters!]
        let dictionary = app(305, "com.apple.dictionary", "/System/Applications/Dictionary.app")
        let lookup = record(305, 1, dictionary.executablePath)
        try check(Policy.recommend(app: dictionary, name: "Dictionary", protection: nil, processes: [lookup],
                                  previous: [lookup.identity: lookup.counters!], seconds: 5, docker: .unknown).kind == .candidate,
                  "verified passive utility can be a candidate beyond Calculator")
        let busy = ProcessCounters(footprint: 100, cpu: 0, diskRead: 0, diskWrite: 0)
        try check(Policy.cpuPercent(calc, previous: busy, seconds: 2) == 0.0000005,
                  "CPU uses an interval delta in nanoseconds")
        try check(Policy.cpuPercent(calc, previous: nil, seconds: 2) == nil,
                  "CPU is unavailable in the first sample")
        try check(Policy.recommend(app: calculator, name: "Calculator", protection: nil, processes: [calc],
                                   previous: prior, seconds: 5, docker: .unknown).kind == .candidate,
                  "conservative candidate requires a known app and two observations")
        try check(Policy.recommend(app: a, name: "Editor", protection: nil, processes: [records[200]!],
                                   previous: prior, seconds: 5, docker: .unknown).kind == .caution,
                  "unknown app remains cautious while idle")
        let busyChild = record(308, 300, "/Applications/Example.app/Contents/Worker")
        let inactiveChild = record(313, 300, "/bin/sleep")
        let earlier = ProcessCounters(footprint: 100, cpu: 0, diskRead: 0, diskWrite: 0)
        let runningChild = ProcessRecord(identity: busyChild.identity, parent: busyChild.parent, flags: 0,
                                         path: busyChild.path, name: "Worker",
                                         counters: ProcessCounters(footprint: 100, cpu: 900_000_000, diskRead: 0, diskWrite: 0))
        let activities = [calc.identity: calc.counters!, runningChild.identity: earlier,
                          inactiveChild.identity: inactiveChild.counters!]
        let mixedDecision = Policy.recommend(app: calculator, name: "Calculator", protection: nil,
                                             processes: [calc, inactiveChild, runningChild], previous: activities,
                                             seconds: 5, docker: .unknown)
        try check(mixedDecision.kind == .caution && mixedDecision.active,
                  "an active child and an idle sibling never promote their parent app")
        let uncertainParent = Policy.recommend(app: calculator, name: "Calculator", protection: nil,
                                                processes: [calc], previous: activities, seconds: 5,
                                                docker: .unknown, relatedTasks: true)
        try check(uncertainParent.kind == .caution,
                  "unassigned related work blocks an otherwise passive parent recommendation")
        let parallels = app(314, "com.parallels.desktop.console", "/Applications/Parallels Desktop.app")
        let virtualMachine = Policy.recommend(app: parallels, name: "Parallels Desktop", protection: nil,
                                              processes: [], previous: [:], seconds: 5, docker: .unknown,
                                              parallels: .parse("running\nstopped\n"))
        try check(virtualMachine.kind == .caution && virtualMachine.active,
                  "a running Parallels VM keeps the main application out of recommendations")
        try check(!Policy.isParallels("com.parallels.integration.terminal"),
                  "VM status is attached to the host and not Parallels integration helpers")

        let claudeApp = app(315, "com.anthropic.claudefordesktop", "/Applications/Claude.app")
        let claudeUnknown = Policy.recommend(app: claudeApp, name: "Claude", protection: nil,
                                             processes: [inactiveChild], previous: activities, seconds: 5, docker: .unknown)
        try check(claudeUnknown.kind == .caution && !claudeUnknown.active,
                  "quiet Claude work stays uncertain and cannot promote the whole app")
        var shell = record(401, 1, "/bin/zsh")
        shell.terminal = .attached(device: 1, foreground: false)
        let codexChild = record(402, 401, "/Applications/Codex.app/Contents/Resources/codex")
        // A terminal's, or the Desktop guard would hold it for itself.
        var claudeSibling = record(403, 401, "/opt/homebrew/bin/claude")
        claudeSibling.terminal = .attached(device: 1, foreground: true)
        let codexMCP = record(404, 402, "/opt/homebrew/bin/node")
        let scopes = ProcessProtections(records: [401: shell, 402: codexChild, 403: claudeSibling, 404: codexMCP],
                                        apps: [], userProtected: [],
                                        ledger: ProtectionLedger(responsible: { _ in nil }))
        try check(scopes.reason(for: shell) != nil && scopes.reason(for: codexChild) != nil
                    && scopes.reason(for: codexMCP) != nil && scopes.reason(for: claudeSibling) == nil,
                  "Codex ancestors and descendants are protected without blocking unrelated siblings")
        let ledger = ProtectionLedger(responsible: { $0 == 503 ? 500 : nil })
        let agent = record(500, 1, "/opt/homebrew/bin/codex")
        let middle = record(501, 500, "/bin/zsh", 101)
        let server = record(502, 501, "/opt/homebrew/bin/node", 102)
        ledger.observe([500: agent, 501: middle, 502: server])
        func reason(_ record: ProcessRecord, among others: [ProcessRecord] = [],
                    using memory: ProtectionLedger) -> String? {
            let all = Dictionary(uniqueKeysWithValues: (others + [record]).map { ($0.identity.pid, $0) })
            return ProcessProtections(records: all, apps: [], userProtected: [], ledger: memory).reason(for: record)
        }
        let orphan = record(502, 1, "/opt/homebrew/bin/node", 102)
        try check(reason(orphan, using: ledger) != nil,
                  "a Codex descendant stays protected after its parents exit")
        try check(ProcessProtections(records: [502: orphan], apps: [], userProtected: [], ledger: ledger).isCodexBound(502),
                  "the application quit route sees a remembered orphan")
        try check(reason(record(502, 1, "/opt/homebrew/bin/node", 200), using: ledger) == nil,
                  "a reused PID does not inherit earlier protection")
        try check(reason(record(503, 1, "/bin/sleep", 103), among: [agent], using: ledger) != nil
                    && reason(record(504, 1, "/bin/sleep", 103), among: [agent], using: ledger) == nil,
                  "the optional responsible-process signal only adds protection")
        try check(reason(orphan, using: ProtectionLedger(responsible: { _ in nil })) == nil,
                  "without history or a signal an orphan is judged as before")

        let chained = ProtectionLedger(responsible: { [505: 500, 506: 505, 507: 506][$0] })
        let orphans = [record(505, 1, "/bin/sleep", 103), record(506, 1, "/bin/sleep", 104),
                       record(507, 1, "/bin/sleep", 105)]
        try check(chained.observe(Dictionary(uniqueKeysWithValues: (orphans + [agent]).map { ($0.identity.pid, $0) })).count == 4,
                  "responsibility chains are adopted in one scan regardless of order")

        let docker = app(301, "com.docker.docker", "/Applications/Docker.app")
        try check(Policy.recommend(app: docker, name: "Docker", protection: nil, processes: [],
                                   previous: [:], seconds: 5, docker: .running(2)).reason.contains("2"),
                  "running Docker containers and unavailable Docker status are cautious")
        try check(Policy.recommend(app: docker, name: "Docker", protection: nil, processes: [],
                                   previous: [:], seconds: 5, docker: .unknown).reason.contains("doğrulanamadı"),
                  "unavailable Docker status stays explicit")
        let xcode = app(302, "com.apple.dt.Xcode", "/Applications/Xcode.app")
        try check(Policy.recommend(app: xcode, name: "Xcode", protection: nil, processes: [],
                                   previous: [:], seconds: 5, docker: .unknown).kind == .caution,
                  "development activity uncertainty is recognized by the recommendation rule")
        let system = app(303, "com.apple.finder", "/System/Library/CoreServices/Finder.app")
        let codex = app(304, "local.codex", "/Applications/Codex.app")
        let chat = app(306, "com.openai.chat", "/Applications/ChatGPT.app")
        let chrome = app(307, "com.google.Chrome", "/Applications/Google Chrome.app")
        try check(Policy.protection(for: chrome, name: "Google Chrome", flaggedSystem: false, prohibited: false, userProtected: false, codexHost: false) == nil,
                  "verified Chrome primary app is not protected as a system component")
        try check(Policy.isChatGPT(chat.bundleID, name: "ChatGPT", path: chat.bundlePath),
                  "ChatGPT always matches session protection")
        let matlabPIDs: [pid_t] = [67759, 85550, 6124, 97027, 86945]
        let matlabRoot = app(309, "com.mathworks.matlab", "/Applications/MATLAB_R2026b.app")
        let standalone = matlabPIDs.map { record($0, 1, matlabRoot.bundlePath + "/bin/maca64/MATLAB", 101) }
        let mixed = standalone + [record(309, 1, matlabRoot.executablePath)]
        let trial = ProcessGroups.assign(records: Dictionary(uniqueKeysWithValues: mixed.map { ($0.identity.pid, $0) }),
                                         roots: [AppRoot(identity: matlabRoot)], workspacePIDs: Set(matlabPIDs))
        try check(Set(trial.unassigned.map(\.identity.pid)) == Set(matlabPIDs)
                    && trial.groups[309]?.count == 1,
                  "five captured MATLAB launcher PIDs stay visible as independent processes")
        let replay = ApplicationSample.collect(apps: [], frontmost: nil, heldForeground: nil,
                                               lastForeground: [:], protectedIDs: [], previous: nil,
                                               records: Dictionary(uniqueKeysWithValues: standalone.map { ($0.identity.pid, $0) }))
        try check(Set(replay.background.map(\.id.pid)) == Set(matlabPIDs)
                    && replay.background.allSatisfy { $0.displayName == "MATLAB" }
                    && replay.allProcesses.filter { $0.matches("matlab") }.count == 5
                    && replay.allProcesses.filter { $0.matches("67759") }.count == 1,
                  "the five original MATLAB PIDs reach the panel model and cannot be individually closed")
        try check(ProcessRole.identify(standalone[0], arguments: ["MATLAB", "-engine"]) == .matlabEngine,
                  "explicit Engine marker distinguishes MATLAB Engine")
        let node = record(310, 1, "/opt/homebrew/bin/node")
        let python = record(311, 1, "/opt/homebrew/bin/python3")
        let claude = record(312, 1, "/opt/homebrew/bin/claude")
        try check(ProcessRole.identify(node, arguments: ["node", "/path/mcp-server-test"]) == .mcp
                    && ProcessRole.identify(node, arguments: ["node", "server.js", "--mcp-config"]) == .node
                    && ProcessRole.identify(python, arguments: ["python3", "task.py"]) == .python
                    && ProcessRole.identify(claude, arguments: []) == .claude,
                  "MCP server entry points, Claude, Python and Node are distinct")
        let order = ProcessTree.ordered(Array(records.values))
        try check(order.count == records.count && order.first(where: { $0.0.identity.pid == 206 })?.1 == 2,
                  "tree preserves each PID and indents valid descendants")

        for (target, name, active, user, host) in [
            (system, "Finder", false, false, false), (codex, "Codex", false, false, false),
            (chat, "ChatGPT", false, false, false),
            (a, "Editor", false, true, false),
            (a, "Editor", false, false, true), (app(getpid(), "local.memory", "/Memory.app"), "Memory", false, false, false)
        ] {
            try check(Policy.protection(for: target, name: name, flaggedSystem: false,
                                        prohibited: false, userProtected: user, codexHost: host) != nil,
                      "protection holds for \(name) [active=\(active) user=\(user) host=\(host)]")
        }

        let metrics = SystemMemory.collect(fallbackPressure: nil)
        try check(metrics.total > 0 && metrics.used != nil && Int(0)...100 ~= (metrics.percent ?? -1),
                  "Mach VM memory and percentage are valid")
        try check(metrics.compressed != nil && metrics.swap != nil && metrics.pressure != nil,
                  "compressor, swap and kernel pressure are readable without administrator access")
        print("METRICS total=\(metrics.total) used=\(metrics.used!) compressed=\(metrics.compressed!) swap=\(metrics.swap!) pressure=\(metrics.pressure!.rawValue)")
        try compareNativeTools()
    }

    static func menuStatusTests() throws {
        func memory(_ used: UInt64?, _ pressure: Pressure?) -> SystemMemory {
            SystemMemory(total: 100, used: used, compressed: nil, swap: nil, pressure: pressure)
        }
        let cases: [(pressure: Pressure?, symbol: String, toolTip: String, label: String)] = [
            (.normal, "memorychip", "Memory · Bellek baskısı: Normal · Bellek kullanımı 62%",
             "Memory, bellek baskısı normal, bellek kullanımı 62%"),
            (.warning, "exclamationmark.triangle", "Memory · Bellek baskısı: Yüksek · Bellek kullanımı 62%",
             "Memory, bellek baskısı yüksek, bellek kullanımı 62%"),
            (.critical, "exclamationmark.triangle.fill", "Memory · Bellek baskısı: Kritik · Bellek kullanımı 62%",
             "Memory, bellek baskısı kritik, bellek kullanımı 62%"),
            (nil, "memorychip", "Memory · Bellek kullanımı 62%", "Memory, bellek kullanımı 62%")
        ]
        for item in cases {
            let status = MenuStatus(memory(62, item.pressure))
            try check(status.symbol == item.symbol && status.toolTip == item.toolTip
                        && status.accessibilityLabel == item.label && status.accessibilityLabel.hasSuffix("%"),
                      "menu bar: symbol and texts for pressure \(item.pressure?.title ?? "unread")")
        }
        try check(MenuStatus(nil).label == "—" && MenuStatus(memory(nil, .warning)).label == "—"
                    && MenuStatus(memory(nil, .warning)).toolTip == "Memory · Bellek baskısı: Yüksek · Bellek kullanımı —",
                  "menu bar: an unread percentage is a dash")
        try check(MenuStatus(memory(62, .normal)) != MenuStatus(memory(62, .warning))
                    && MenuStatus(memory(62, .warning)) == MenuStatus(memory(62, .warning)),
                  "menu bar: two readings differ when only the pressure does")

        var menu = MenuStatusChange()
        let first = menu.take(memory(62, .normal))
        try check(first == MenuStatus(memory(62, .normal)) && menu.last == first, "menu bar: the first status is drawn")
        let raised = menu.take(memory(62, .warning))
        try check(raised == MenuStatus(memory(62, .warning)) && menu.last == raised,
                  "menu bar: pressure alone, at the same percentage, draws the item again")
        try check(menu.take(memory(62, .warning)) == nil && menu.last == raised,
                  "menu bar: the same status is not drawn twice")
        let moved = menu.take(memory(63, .warning))
        try check(moved?.percent == 63 && menu.last == moved, "menu bar: a new percentage draws the item again")
    }

    /// Checks the CPU unit against `getrusage`, which the kernel reports in seconds and
    /// microseconds. A hand-built counter cannot catch a wrong unit; a live one can.
    static func cpuUnitTests() throws {
        try check(ProcessRecord.nanoseconds(machTicks: 24_000_000, numer: 125, denom: 3) == 1_000_000_000,
                  "Apple Silicon Mach ticks convert to nanoseconds")
        try check(ProcessRecord.nanoseconds(machTicks: 1_000, numer: 1, denom: 1) == 1_000
                    && ProcessRecord.nanoseconds(machTicks: .max / 125, numer: 125, denom: 3) > .max / 125,
                  "identity timebase and large tick counts convert without overflow")
        func reference() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
            return seconds(usage.ru_utime) + seconds(usage.ru_stime)
        }
        guard let start = ProcessRecord.counters(getpid()) else {
            throw VerificationFailure(description: "own counters unavailable")
        }
        let referenceStart = reference()
        let clock = ContinuousClock()
        let began = clock.now
        while began.duration(to: clock.now) < .seconds(1) {}
        let referenceDelta = reference() - referenceStart
        guard let end = ProcessRecord.counters(getpid()) else {
            throw VerificationFailure(description: "own counters unavailable")
        }
        let measured = Double(end.cpu - start.cpu) / 1e9
        print(String(format: "CPU_UNIT counters=%.3fs getrusage=%.3fs", measured, referenceDelta))
        try check(referenceDelta > 0.2 && abs(measured - referenceDelta) / referenceDelta < 0.05,
                  "live CPU counters agree with getrusage within 5 percent")
    }

    static func activityTests() throws {
        func identity(_ pid: pid_t, _ seconds: UInt64 = 100) -> ProcessIdentity {
            ProcessIdentity(pid: pid, uid: getuid(), startSeconds: seconds, startMicros: 0)
        }
        /// `cpu` is in milliseconds, so that 10 ms per second is 1% of a core.
        func record(_ pid: pid_t, cpu: UInt64 = 0, read: UInt64 = 0, write: UInt64 = 0, footprint: UInt64 = 100,
                    started: UInt64 = 100, path: String = "/bin/sleep") -> ProcessRecord {
            ProcessRecord(identity: identity(pid, started), parent: 1, flags: 0, path: path, name: "App",
                          counters: ProcessCounters(footprint: footprint, cpu: cpu * 1_000_000,
                                                    diskRead: read, diskWrite: write))
        }
        let start = SuspendingClock.now
        func at(_ seconds: Int) -> SuspendingClock.Instant { start + .seconds(seconds) }
        func close(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } == true }

        let ledger = ActivityLedger(hasExited: { _ in false })
        ledger.observe([record(700)], at: at(0))
        let first = ledger.activity(for: identity(700))
        try check(first?.cpu == nil && first?.disk == nil && first?.footprintSlope == nil && first?.lastActiveAt == nil,
                  "one reading leaves rates and activity unknown")

        ledger.observe([record(700, cpu: 1_000, read: 6_000, write: 4_000, footprint: 1_100)], at: at(10))
        let second = ledger.activity(for: identity(700))
        try check(close(second?.cpu?.short, 10) && close(second?.cpu?.long, 10) && close(second?.disk?.short, 1_000)
                    && close(second?.footprintSlope, 100) && second?.lastActiveAt == at(10),
                  "the first window seeds both CPU and disk averages")
        ledger.observe([record(700, cpu: 1_000, read: 6_000, write: 4_000, footprint: 50)], at: at(70))
        let third = ledger.activity(for: identity(700))
        try check(close(third?.cpu?.short, 10 * exp(-1.0)) && close(third?.cpu?.long, 10 * exp(-0.1))
                    && close(third?.disk?.short, 1_000 * exp(-1.0)),
                  "averages decay by elapsed time against the short and long time constants")
        try check(third?.footprintMin == 50 && third?.footprintMax == 1_100 && third?.lastActiveAt == at(10)
                    && third?.firstSeen == at(0),
                  "footprint range, first sighting and last activity are retained while quiet")

        func activeAfterWindow(cpu: UInt64 = 0, read: UInt64 = 0, write: UInt64 = 0) -> Bool {
            let trial = ActivityLedger(hasExited: { _ in false })
            trial.observe([record(701)], at: at(0))
            trial.observe([record(701, cpu: cpu, read: read, write: write)], at: at(10))
            return trial.activity(for: identity(701))?.lastActiveAt != nil
        }
        try check(!activeAfterWindow(cpu: 100) && activeAfterWindow(cpu: 101),
                  "CPU is active only above 1 percent of a core")
        try check(!activeAfterWindow(read: 1_310_720, write: 1_310_720)
                    && activeAfterWindow(read: 1_310_720, write: 1_310_730),
                  "disk is active only above 256 KB per second, reads and writes together")

        let short = ActivityLedger(hasExited: { _ in false })
        short.observe([record(702)], at: at(0))
        short.observe([record(702, cpu: 40, footprint: 900)], at: at(2))
        try check(short.activity(for: identity(702))?.cpu == nil && short.activity(for: identity(702))?.footprintMax == 900,
                  "a reading inside the window updates the footprint range but judges no rate")
        short.observe([record(702, cpu: 40)], at: at(8))
        try check(close(short.activity(for: identity(702))?.cpu?.short, 0.5)
                    && short.activity(for: identity(702))?.lastActiveAt == nil,
                  "a burst is judged over the whole window")
        short.observe([record(702, cpu: 10)], at: at(20))
        try check(close(short.activity(for: identity(702))?.cpu?.short, 0.5),
                  "counters that go backwards restart the window without a rate")
        short.observe([ProcessRecord(identity: identity(702), parent: 1, flags: 0, path: nil, name: "App", counters: nil)],
                      at: at(30))
        try check(close(short.activity(for: identity(702))?.cpu?.short, 0.5)
                    && short.activity(for: identity(702))?.countersAt == at(20),
                  "a missing reading neither counts as quiet nor moves the window")

        var exited: Set<ProcessIdentity> = []
        let pruning = ActivityLedger(hasExited: { exited.contains($0) })
        pruning.observe([record(703)], at: at(0))
        pruning.observe([record(703, cpu: 5_000)], at: at(10))
        pruning.observe([], at: at(20))
        try check(pruning.activity(for: identity(703)) != nil,
                  "a process missing from a snapshot is kept until its exit is confirmed")
        exited = [identity(703)]
        pruning.observe([record(703, started: 200)], at: at(30))
        let reused = pruning.activity(for: identity(703, 200))
        try check(pruning.activity(for: identity(703)) == nil && pruning.count == 1 && reused?.cpu == nil
                    && reused?.lastActiveAt == nil && reused?.firstSeen == at(30),
                  "a reused PID starts fresh and the exited process is pruned")

        var schedule = SamplingSchedule()
        let base = ContinuousClock.now
        func scans(_ range: ClosedRange<Int>, step: Int, _ pressure: Pressure?) -> [(Int, SamplingSchedule.Scan)] {
            stride(from: range.lowerBound, through: range.upperBound, by: step).map {
                ($0, schedule.closedPanel(at: base + .seconds($0), pressure: pressure))
            }
        }
        let calm = scans(0...120, step: 5, .normal)
        try check(calm.filter { $0.1 == .activity }.map(\.0) == [0, 60, 120]
                    && calm.filter { $0.1 != .none }.map(\.0) == Array(stride(from: 0, through: 120, by: 10)),
                  "normal pressure reads counters every 60 seconds and lineage every 10")
        try check(scans(130...180, step: 10, .warning).filter { $0.1 == .activity }.map(\.0) == [140, 160, 180]
                    && SamplingSchedule.activityPeriod(.critical) == .seconds(20)
                    && SamplingSchedule.activityPeriod(nil) == .seconds(60),
                  "warning and critical pressure read counters every 20 seconds")

        func parent(_ pid: pid_t, _ path: String) -> ProcessRecord { record(pid, path: path) }
        let candidates = [parent(801, "/bin/zsh"), parent(802, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
                          parent(803, "/opt/homebrew/bin/claude"), parent(804, "/opt/homebrew/bin/codex"),
                          parent(805, "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper")]
        try check(ForkWatcher.parents(in: candidates).map(\.pid) == [804, 803, 802]
                    && ForkWatcher.parents(in: (900..<950).map { parent($0, "/opt/homebrew/bin/claude") }).count == ForkWatcher.limit,
                  "only a bounded set of Codex, Claude and terminal parents is watched")
        try check(ForkWatcher.delay(sinceLastScan: nil) == ForkWatcher.settle
                    && ForkWatcher.delay(sinceLastScan: .milliseconds(500)) == .milliseconds(1_500)
                    && ForkWatcher.delay(sinceLastScan: .seconds(30)) == ForkWatcher.settle,
                  "quick scans are throttled however often a parent forks")
    }

    /// PID reuse and unreadable processes during the walk, which cannot be provoked for real.
    static func subtreeTests() throws {
        func identity(_ pid: pid_t, _ start: UInt64 = 1) -> ProcessIdentity {
            ProcessIdentity(pid: pid, uid: getuid(), startSeconds: start, startMicros: 0)
        }
        // 10 -> 11 -> 12. `answers` replaces the first lookups of a PID, to break one check at a time.
        typealias Answer = (identity: ProcessIdentity, parent: pid_t)?
        let parents: [pid_t: pid_t] = [10: 1, 11: 10, 12: 11]
        func walk(_ answers: [pid_t: [Answer]]) -> Set<pid_t> {
            var remaining = answers
            return Set(ProcessRecord.subtree(of: [identity(10)], link: { pid in
                if remaining[pid]?.isEmpty == false { return remaining[pid]!.removeFirst() }
                return parents[pid].map { (identity(pid), $0) }
            }, read: { pid in
                parents[pid].map { ProcessRecord(identity: identity(pid), parent: $0, flags: 0,
                                                 path: nil, name: "fake", counters: nil) }
            }, children: { pid in parents.filter { $0.value == pid }.map(\.key) }).keys)
        }
        let child: Answer = (identity(11), 10)
        try check(walk([:]) == [10, 11, 12], "a confirmed descendant is walked into")
        try check(walk([10: [nil]]) == [10], "an unconfirmed root is kept but not walked into")
        try check(walk([11: [nil]]) == [10, 11], "unidentified before the listing: not walked into")
        try check(walk([11: [(identity(11), 99)]]) == [10, 11], "another parent before the listing: not walked into")
        try check(walk([11: [child, nil]]) == [10, 11], "unidentified after the listing: not walked into")
        try check(walk([11: [child, (identity(11, 2), 10)]]) == [10, 11], "PID reused during the listing: not walked into")
        try check(walk([11: [child, (identity(11), 99)]]) == [10, 11], "reparented during the listing: not walked into")
        try check(walk([10: [(identity(10), 1), (identity(10, 2), 1)]]) == [10, 11],
                  "parent PID reused during the listing: not walked into")

        try check(walk([11: [child, child, (identity(11, 2), 10)], 12: [nil]]) == [10, 11],
                  "a record naming a reused parent PID is dropped")
        try check(walk([11: [child, child, nil], 12: [nil]]) == [10, 11, 12],
                  "a record whose parent merely exited is kept")

        // The remembered classification follows the path, not the process.
        let cached = ProtectionLedger(responsible: { _ in nil })
        func one(_ path: String?, _ name: String) -> [pid_t: ProcessRecord] {
            [30: ProcessRecord(identity: identity(30), parent: 1, flags: 0, path: path, name: name, counters: nil)]
        }
        try check(cached.observe(one("/bin/sh", "sh")).isEmpty
                    && cached.observe(one("/opt/homebrew/bin/codex", "sh")) == [identity(30)],
                  "a process that execs Codex is classified again")
        let unnamed = ProtectionLedger(responsible: { _ in nil })
        try check(unnamed.observe(one(nil, "sh")).isEmpty && unnamed.observe(one(nil, "codex")) == [identity(30)],
                  "without a path the name decides, and is not confused with another")

        // A parent PID that now belongs to a later process is not a parent.
        func record(_ pid: pid_t, _ parent: pid_t, _ path: String, _ start: UInt64) -> ProcessRecord {
            ProcessRecord(identity: identity(pid, start), parent: parent, flags: 0, path: path,
                          name: "fake", counters: nil)
        }
        let protected = ProtectionLedger(responsible: { _ in nil }).observe(
            [20: record(20, 1, "/opt/homebrew/bin/codex", 5), 21: record(21, 20, "/bin/sleep", 1)])
        try check(protected == [identity(20, 5)], "a reused parent PID passes no protection to an older process")
    }

    /// Live kernel events and lineage, using only processes started here.
    static func forkTests() async throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `read` is built in, so the shell forks only when told to.
        shell.arguments = ["-c", "read go; for i in 1 2 3 4 5; do /bin/sleep 3 </dev/null & done; read stop; wait"]
        let input = Pipe()
        shell.standardInput = input
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        guard let record = ProcessRecord.read(shell.processIdentifier) else {
            throw VerificationFailure(description: "own shell is unreadable")
        }
        let lock = NSLock()
        var scanned: [[ProcessIdentity]] = []
        var trees: [[pid_t: ProcessRecord]] = []
        let watcher = ForkWatcher(scan: { parents in
            let tree = ProcessRecord.subtree(of: parents)
            lock.withLock {
                scanned.append(parents)
                trees.append(tree)
            }
        })
        watcher.watch([record.identity])
        try check(watcher.watched == [record.identity], "a parent is watched by identity")
        input.fileHandleForWriting.write(Data("go\n".utf8))
        // Shorter than the gap, so a fork that lands late in the burst cannot add a second scan yet.
        try await Task.sleep(for: .seconds(1))
        let (calls, tree) = lock.withLock { (scanned, trees.last ?? [:]) }
        try check(calls.count == 1 && calls.first == [record.identity],
                  "a burst of real forks asks for one quick scan of that parent")
        try check(tree[record.identity.pid] != nil && tree[getpid()] != nil
                    && tree.values.contains { $0.parent == record.identity.pid },
                  "the quick scan holds the parent, its ancestors and its living children")
        let reused = ProcessIdentity(pid: record.identity.pid, uid: record.identity.uid,
                                     startSeconds: record.identity.startSeconds - 1,
                                     startMicros: record.identity.startMicros)
        try check(ProcessRecord.subtree(of: [reused]).isEmpty, "a reused PID is not scanned as the watched parent")
        let stale = watcher.ticket
        watcher.pause()
        watcher.resume()
        watcher.watch([record.identity], ticket: stale)
        try check(watcher.watched.isEmpty, "a sample begun before sleep cannot restore watched parents")
        watcher.watch([record.identity], ticket: watcher.ticket)
        try check(watcher.watched == [record.identity], "a fresh sample watches again after sleep")
        watcher.pause()
        watcher.watch([record.identity])
        try check(watcher.watched.isEmpty, "nothing is watched while paused for sleep")
        watcher.resume()
        watcher.watch([record.identity])
        watcher.watch([])
        try check(watcher.watched.isEmpty, "replacing the watched set releases old parents")

        try check(!ProcessRecord.hasExited(record.identity), "a running process is not confirmed as exited")
        input.fileHandleForWriting.write(Data("stop\n".utf8))
        shell.waitUntilExit()
        try check(ProcessRecord.hasExited(record.identity), "an exited process is confirmed")
        let before = lock.withLock { scanned.count }
        watcher.watch([record.identity])
        try await Task.sleep(for: .milliseconds(300))
        try check(lock.withLock { scanned.count } == before && watcher.watched.isEmpty,
                  "watching a parent that already exited is harmless")
        watcher.watch([])
        let own = ProcessRecord.read(getpid())!.identity
        try check(ProcessRecord.hasExited(ProcessIdentity(pid: own.pid, uid: own.uid,
                                                          startSeconds: own.startSeconds - 1, startMicros: own.startMicros)),
                  "a reused PID counts as the earlier process having exited")
    }

    static func signalUnitTests() throws {
        func held(_ entries: [Int: [[String: Any]]]) -> [pid_t: Set<String>]? {
            PowerAssertions.parse(Dictionary(uniqueKeysWithValues: entries.map { (NSNumber(value: $0.key), $0.value) })
                as NSDictionary)
        }
        try check(PowerAssertions.parse([50: [["AssertType": "PreventUserIdleSystemSleep"]]] as NSDictionary) == nil,
                  "an assertion without a level leaves the answer unknown")
        try check(["on", 0.5].allSatisfy { (level: Any) in
                      PowerAssertions.parse([50: [["AssertType": "PreventUserIdleSystemSleep",
                                                   "AssertLevel": level]]] as NSDictionary) == nil
                  },
                  "a level that is not a whole number leaves the answer unknown")
        let parsed = held([50: [["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": 255,
                                 "AssertName": "/Users/someone/secret.mov", "AssertionOnBehalfOfPID": 60],
                                ["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 0]]])
        try check(parsed == [50: ["PreventUserIdleSystemSleep"], 60: ["PreventUserIdleSystemSleep"]],
                  "only active assertion types are kept, and credited to the app they are held for")
        try check(PowerAssertions.parse(nil) == [:] && PowerAssertions.parse([NSNumber(value: 50): "?"] as NSDictionary) == nil
                    && held([50: [["AssertLevel": 255]]]) == nil,
                  "no assertions reads as none, an unexpected shape as unknown")

        var info = proc_bsdinfo()
        info.e_tdev = UInt32.max
        try check(TerminalState(info) == .detached, "a process without a controlling terminal is detached")
        info.pbi_flags = UInt32(PROC_FLAG_CONTROLT)
        info.e_tdev = 16
        info.pbi_pgid = 7
        try check(TerminalState(info) == .attached(device: 16, foreground: nil),
                  "a terminal that names no foreground job leaves it unknown")
        info.e_tpgid = 7
        let front = TerminalState(info)
        info.e_tpgid = 8
        try check(front == .attached(device: 16, foreground: true)
                    && TerminalState(info) == .attached(device: 16, foreground: false),
                  "the foreground job is the one whose process group the terminal names")

        try check(UserPresence.isPresent(idle: 0) == true && UserPresence.isPresent(idle: 299.9) == true
                    && UserPresence.isPresent(idle: 300) == false,
                  "the user counts as away after five minutes without input")
        try check([nil, -1, .nan, .infinity].allSatisfy { UserPresence.isPresent(idle: $0) == nil },
                  "an unusable idle reading leaves presence unknown")

        let start = SuspendingClock.now
        let identity = ProcessIdentity(pid: 700, uid: getuid(), startSeconds: 100, startMicros: 0)
        let ledger = ActivityLedger(hasExited: { _ in false })
        func observe(_ seconds: Int, cpu: UInt64, _ present: Bool?) -> Double? {
            ledger.observe([ProcessRecord(identity: identity, parent: 1, flags: 0, path: "/bin/sleep", name: "App",
                                          counters: ProcessCounters(footprint: 1, cpu: cpu * 1_000_000,
                                                                    diskRead: 0, diskWrite: 0))],
                           at: start + .seconds(seconds), present: present)
            return ledger.activity(for: identity)?.quietPresent
        }
        try check(observe(0, cpu: 0, true) == nil && observe(60, cpu: 0, nil) == nil,
                  "quiet time is unknown without a judged window and a known presence")
        try check(observe(120, cpu: 0, true) == nil && observe(180, cpu: 0, true) == 60
                    && observe(240, cpu: 0, false) == 60 && observe(300, cpu: 0, true) == 60
                    && observe(360, cpu: 0, true) == 120,
                  "quiet time accrues only between two readings that both found the user")
        try check(observe(420, cpu: 6_000, nil) == 0 && observe(480, cpu: 6_000, true) == 0
                    && observe(540, cpu: 6_000, true) == 60,
                  "activity restarts the quiet time, whether or not the user is there")
        try check(observe(4_140, cpu: 6_000, true) == 60,
                  "a gap longer than the presence threshold is not counted")

        let base = Date(timeIntervalSince1970: 1_000)
        let first = ForegroundKey(pid: 10, launchDate: base), second = ForegroundKey(pid: 11, launchDate: base)
        var history = ForegroundHistory(since: base)
        history.activate(first, at: base + 10)
        history.activate(second, at: base + 20)
        try check(history.use(of: second) == .inFront && history.use(of: first) == .leftAt(base + 20)
                    && history.use(of: ForegroundKey(pid: 12, launchDate: base)) == .notSince(base),
                  "foreground history tells in front, last used and not used since watching began")
        history.deactivate(at: base + 30)
        try check(history.current == nil && history.use(of: second) == .leftAt(base + 30),
                  "nothing stays in front through sleep")
        history.keep([second])
        try check(history.use(of: first) == .notSince(base) && history.last.count == 1,
                  "apps that are gone are dropped from the history")
        let beforeSleep = history.unused(of: second, at: base + 40)
        history.interrupted(until: base + 3_630)
        try check(beforeSleep == 10 && history.unused(of: second, at: base + 3_635) == 5
                    && history.unused(of: first, at: base + 3_635) == 5 && history.use(of: second) == .leftAt(base + 30),
                  "time the Mac slept or was not watched never counts as time an app went unused")

        var schedule = SamplingSchedule()
        let now = ContinuousClock.now
        func due(_ seconds: Int, _ pressure: Pressure) -> Bool {
            schedule.signalsDue(at: now + .seconds(seconds), pressure: pressure)
        }
        try check(due(0, .normal) && !due(5, .normal) && !due(55, .normal) && due(60, .normal)
                    && !due(70, .warning) && due(80, .warning),
                  "signals are read at the activity period even with the panel open")
    }

    /// Real sockets, descriptors, assertions and terminals, of this process and processes started here.
    static func signalLiveTests() async throws {
        func loopback(_ type: Int32, port: UInt16 = 0) throws -> (fd: Int32, port: UInt16) {
            let fd = socket(AF_INET, type, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = port.bigEndian
            var length = socklen_t(address.sin_len)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
            guard fd >= 0, bound else { throw VerificationFailure(description: "no loopback socket") }
            return (fd, UInt16(bigEndian: address.sin_port))
        }
        func connect(_ fd: Int32, to port: UInt16) -> Bool {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = port.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }
        func snapshot() throws -> (counts: [UInt32: Int], ports: Set<ListeningPort>) {
            guard let files = Descriptors.list(getpid()), let ports = Descriptors.listening(getpid(), files) else {
                throw VerificationFailure(description: "own descriptors are unreadable")
            }
            return (Descriptors.counts(files), ports)
        }

        let before = try snapshot()
        let tcp = try loopback(SOCK_STREAM)
        guard listen(tcp.fd, 4) == 0 else { throw VerificationFailure(description: "listen failed") }
        let udp = try loopback(SOCK_DGRAM)
        // None of these accepts anything: a client, its accepted end, a connected and an unbound UDP socket.
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard connect(client, to: tcp.port) else { throw VerificationFailure(description: "connect failed") }
        let accepted = accept(tcp.fd, nil, nil)
        let talking = socket(AF_INET, SOCK_DGRAM, 0)
        let unbound = socket(AF_INET, SOCK_DGRAM, 0)
        guard accepted >= 0, connect(talking, to: udp.port) else {
            throw VerificationFailure(description: "socket setup failed")
        }
        let file = open("/dev/null", O_RDONLY)
        var opened = [tcp.fd, udp.fd, client, accepted, talking, unbound, file]
        defer { for fd in opened { close(fd) } }
        let after = try snapshot()
        func added(_ type: Int32) -> Int { after.counts[UInt32(type), default: 0] - before.counts[UInt32(type), default: 0] }
        try check(added(PROX_FDTYPE_SOCKET) == 6 && added(PROX_FDTYPE_VNODE) == 1,
                  "open descriptors are counted by type")
        try check(after.ports.subtracting(before.ports) == [ListeningPort(proto: .tcp, port: tcp.port),
                                                           ListeningPort(proto: .udp, port: udp.port)],
                  "only a listening TCP socket and an unconnected bound UDP socket are reported")

        let record = ProcessRecord.read(getpid())!
        let ledger = SignalLedger(hasExited: { _ in false }, assertions: { [:] })
        ledger.observe([record])
        let own = ledger.signals(for: record.identity)
        try check(own?.assertions == [] && own?.listening?.contains(ListeningPort(proto: .tcp, port: tcp.port)) == true
                    && own?.terminal != nil,
                  "the signal ledger keeps one reading per process")
        close(tcp.fd)
        opened.removeFirst()
        ledger.observe([record])
        try check(ledger.signals(for: record.identity)?.listening?.contains(ListeningPort(proto: .tcp, port: tcp.port)) == false,
                  "a closed listener is gone from the next reading")
        let failing = SignalLedger(hasExited: { _ in false }, assertions: { nil })
        failing.observe([record])
        try check(failing.signals(for: record.identity)?.assertions == nil
                    && failing.signals(for: record.identity)?.descriptors != nil,
                  "a failed assertion reading is unknown, not none")
        try check(Descriptors.list(1) == nil, "another user's descriptors are unknown, not none")

        var exited: Set<ProcessIdentity> = []
        var owner: ProcessIdentity? = record.identity
        let pruning = SignalLedger(hasExited: { exited.contains($0) }, assertions: { [:] }, identity: { _ in owner })
        owner = nil
        pruning.observe([record])
        try check(pruning.count == 0, "a PID that cannot be confirmed afterwards is given no signals")
        owner = record.identity
        pruning.observe([record])
        pruning.observe([])
        try check(pruning.count == 1, "signals are kept until the exit is confirmed")
        exited = [record.identity]
        pruning.observe([])
        try check(pruning.count == 0, "signals of an exited process are pruned")

        // Another process's listener and assertion.
        let free = try loopback(SOCK_STREAM)
        close(free.fd)
        func start(_ path: String, _ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardInput = Pipe()
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            return process
        }
        let listener = try start("/usr/bin/nc", ["-l", "127.0.0.1", String(free.port)])
        defer { if listener.isRunning { listener.terminate() } }
        let awake = try start("/usr/bin/caffeinate", ["-i", "-t", "20"])
        defer { if awake.isRunning { awake.terminate() } }
        let children = SignalLedger(hasExited: { _ in false })
        var listening: ProcessSignals?
        var asserting: ProcessSignals?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            let records = [listener, awake].compactMap { ProcessRecord.read($0.processIdentifier) }
            guard records.count == 2 else { continue }
            children.observe(records)
            listening = children.signals(for: records[0].identity)
            asserting = children.signals(for: records[1].identity)
            if listening?.listening?.isEmpty == false, asserting?.assertions?.isEmpty == false { break }
        }
        try check(listening?.listening == [ListeningPort(proto: .tcp, port: free.port)] && listening?.assertions == [],
                  "a child's loopback listener is read")
        try check(asserting?.assertions?.contains("PreventUserIdleSystemSleep") == true && asserting?.listening == [],
                  "a child's power assertion is read")
        let gone = awake.processIdentifier
        awake.terminate()
        awake.waitUntilExit()
        try check(Descriptors.list(gone) == nil, "an exited process's descriptors are unknown, not none")

        // Two jobs on a new pseudo-terminal: job control puts one in the background.
        let script = try start("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c",
                                                   "set -m; /bin/sleep 3 & /bin/sleep 3; wait"])
        defer { if script.isRunning { script.terminate() } }
        var jobs: [TerminalState] = []
        for _ in 0..<20 where jobs.count < 2 {
            try await Task.sleep(for: .milliseconds(100))
            guard let root = ProcessRecord.read(script.processIdentifier) else { continue }
            jobs = ProcessRecord.subtree(of: [root.identity]).values
                .filter { $0.path == "/bin/sleep" }.compactMap(\.terminal)
        }
        let foreground = jobs.compactMap { state -> Bool? in
            if case .attached(_, let foreground) = state { return foreground }
            return nil
        }
        try check(foreground.count == 2 && Set(foreground) == [true, false],
                  "a terminal's foreground and background jobs are told apart")
        script.waitUntilExit()

        let idle = UserPresence.idleSeconds()
        try check(UserPresence.isPresent(idle: idle) != nil, "input idle time is readable without a permission")
    }

    static func compareNativeTools() throws {
        let before = SystemMemory.collect(fallbackPressure: nil)
        let vm = try readCommand("/usr/bin/vm_stat", [])
        let sysctl = try readCommand("/usr/sbin/sysctl", ["-n", "hw.memsize", "hw.memsize_usable", "vm.swapusage",
                                                        "kern.memorystatus_vm_pressure_level"])
        let snapshot = SystemMemory.collect(fallbackPressure: nil)
        let lines = sysctl.split(separator: "\n")
        func pages(_ label: String) throws -> Int64 {
            guard let line = vm.split(separator: "\n").first(where: { $0.hasPrefix(label) }),
                  let field = line.split(separator: ":").last,
                  let number = Int64(field.trimmingCharacters(in: CharacterSet(charactersIn: " ."))) else {
                throw VerificationFailure(description: "vm_stat field missing: " + label)
            }
            return number
        }
        guard let pageSize = vm.split(separator: "\n").first?.split(separator: " ")
            .compactMap({ Int64($0) }).first,
              lines.count == 4, let total = UInt64(lines[0]), let usable = UInt64(lines[1]), usable <= total,
              let pressure = Int32(lines[3]),
              let range = lines[2].range(of: #"used = [0-9.]+M"#, options: .regularExpression),
              let swapMiB = Double(lines[2][range].dropFirst(7).dropLast()),
              let used = snapshot.used, let compressed = snapshot.compressed, let swap = snapshot.swap else {
            throw VerificationFailure(description: "native tool output or Memory sample could not be parsed")
        }
        let compressor = try pages("Pages occupied by compressor:")
        let anonymous = try pages("Anonymous pages:")
        let purgeable = try pages("Pages purgeable:")
        let wired = try pages("Pages wired down:")
        func distance(_ tool: Double, _ first: UInt64?, _ last: UInt64) -> Double {
            let ends = [Double(first ?? last), Double(last)].sorted()
            return max(ends[0] - tool, tool - ends[1], 0)
        }
        let toolUsed = Double((max(0, anonymous - purgeable) + wired + compressor) * pageSize) + Double(total - usable)
        let usedDelta = distance(toolUsed, before.used, used)
        let compressedDelta = distance(Double(compressor * pageSize), before.compressed, compressed)
        let swapDelta = distance(swapMiB * 1_048_576, before.swap, swap)
        print("NATIVE_DELTA used=\(Int(usedDelta)) compressed=\(Int(compressedDelta)) swap=\(Int(swapDelta)) bytes")
        try check(snapshot.total == total && (before.pressure?.rawValue == pressure || snapshot.pressure?.rawValue == pressure),
                  "physical memory and pressure match sysctl")
        let MiB = 1_048_576.0
        try check(usedDelta < 128 * MiB && compressedDelta < 64 * MiB && swapDelta < 32 * MiB,
                  "native RAM, compressor and swap agree with bracketed samples and sampling tolerances")

        try check(ChipTemperature.average([-10, 0, 8.4, 50, 60, 85, 900, .nan]) == 65 && ChipTemperature.average([0, 8.4]) == nil,
                  "the mean of the cores at work is shown, and no number when none answers")
        try check(["Tp1K", "Te06", "Tg0j"].allSatisfy { ChipTemperature.isCore(ChipTemperature.code($0)) }
                      && !["Tf04", "TB0T", "TPD0", "PSTR"].contains { ChipTemperature.isCore(ChipTemperature.code($0)) },
                  "battery and power-management sensors are not taken for cores")
        // A virtual machine has no such sensor.
        if let chip = ChipTemperature.shared.read() {
            try check(chip > 10 && chip < 130, "the live core temperature is plausible")
        }
    }

    private static func readCommand(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VerificationFailure(description: "system command failed: " + path)
        }
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor
    static func applicationTests(_ url: URL) async throws {
        let workspace = NSWorkspace.shared
        let termination = Termination(workspace: workspace)
        let (app, target) = try await launchFixture(url, arguments: [])
        defer { if !app.isTerminated { _ = app.forceTerminate() } }
        let workspaceApps = workspace.runningApplications.compactMap(WorkspaceApp.init)
        let sample = ApplicationSample.collect(apps: workspaceApps, frontmost: nil, heldForeground: nil,
                                               lastForeground: [:], protectedIDs: [], previous: nil)
        let row = sample.rows.first { $0.identity == target }
        try check(row?.processCount == 2 && row?.knownBytes != nil && row?.missingMeasures == 0,
                  "live fixture and its child are grouped with real footprints")
        try check(row?.lastForeground == nil, "unobserved foreground use remains unknown")
        guard let child = row?.tree.first(where: { $0.id != target.process }),
              case .process(let childTarget)? = child.target?.route else {
            throw VerificationFailure(description: "owned fixture child has no manual process action")
        }
        try check(child.recommendation.kind == .caution && child.dependency != nil,
                  "an uncertain owned child keeps a PID-specific action and dependency warning")
        let refusedWithoutConfirmation = await childTarget.request(riskConfirmed: false)
        try check(refusedWithoutConfirmation == .blocked("Süreç durumu değişti. Açık onay gerekiyor."),
                  "owned child requires explicit consent")
        let childClosed = await childTarget.request(riskConfirmed: true)
        try check(childClosed == .closed && !app.isTerminated,
                  "closing an isolated child leaves its real fixture parent running")


        let old = ProcessIdentity(pid: target.process.pid, uid: target.process.uid,
                                  startSeconds: target.process.startSeconds - 10, startMicros: target.process.startMicros)
        let stale = AppIdentity(process: old, bundleID: target.bundleID, bundlePath: target.bundlePath,
                                executablePath: target.executablePath, launchDate: target.launchDate)
        let staleResult = await termination.request(target: stale, original: app, force: false,
                                                    protectedIDs: { [] }, heldForeground: { nil })
        try check(staleResult == .blocked("Uygulama kimliği değişti veya yeniden doğrulanamadı.") && !app.isTerminated,
                  "stale PID identity is rejected before sending a request")
        let guarded = await termination.request(target: target, original: app, force: false,
                                                protectedIDs: { [target.bundleID] }, heldForeground: { nil })
        try check(guarded == .blocked("Korumalı uygulamalar listesinde.") && !app.isTerminated,
                  "user protection is rechecked against the live target")
        let held = await termination.request(target: target, original: app, force: false,
                                             protectedIDs: { [] }, heldForeground: { ForegroundKey(app) })
        try check(held == .blocked("Uygulama ön planda. Açık onay gerekiyor.") && !app.isTerminated,
                  "frontmost protection is rechecked against the live target")
        let closed = await termination.request(target: target, original: app, force: false,
                                               protectedIDs: { [] }, heldForeground: { nil }, riskConfirmed: true)
        try check(closed == .closed && app.isTerminated, "ordinary request exits the isolated fixture")

        let (refusing, refusedTarget) = try await launchFixture(url, arguments: ["--refuse-quit"])
        defer { if !refusing.isTerminated { _ = refusing.forceTerminate() } }
        let refused = await termination.request(target: refusedTarget, original: refusing, force: false,
                                                protectedIDs: { [] }, heldForeground: { nil }, riskConfirmed: true, timeout: .seconds(2))
        try check(refused == .waiting && !refusing.isTerminated,
                  "fixture rejecting normal quit survives without forced termination")
        let forced = await termination.request(target: refusedTarget, original: refusing, force: true,
                                               protectedIDs: { [] }, heldForeground: { nil }, riskConfirmed: true)
        try check(forced == .closed && refusing.isTerminated, "separate force request exits only the isolated fixture")
    }

    @MainActor
    static func launchFixture(_ url: URL, arguments: [String]) async throws -> (NSRunningApplication, AppIdentity) {
        guard Bundle(url: url)?.bundleIdentifier == "local.maligunes.Memory.QuitFixture",
              url.lastPathComponent == "MemoryQuitFixture.app" else {
            throw VerificationFailure(description: "only the isolated Memory fixture may be launched")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        config.arguments = arguments
        let running = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        guard running.bundleIdentifier == "local.maligunes.Memory.QuitFixture",
              running.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
            throw VerificationFailure(description: "Launch Services returned an unexpected application")
        }
        for _ in 0..<30 {
            if running.isFinishedLaunching, let app = WorkspaceApp(running),
               let root = app.root(matching: ProcessRecord.read(running.processIdentifier)) {
                try await Task.sleep(for: .milliseconds(400))
                return (running, root.identity)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let details = "pid=\(running.processIdentifier) finished=\(running.isFinishedLaunching) terminated=\(running.isTerminated) launch=\(String(describing: running.launchDate)) bundle=\(String(describing: running.bundleURL)) exec=\(String(describing: running.executableURL)) kernel=\(String(describing: ProcessRecord.read(running.processIdentifier))) metadata=\(String(describing: WorkspaceApp(running)))"
        if !running.isTerminated { _ = running.forceTerminate() }
        throw VerificationFailure(description: "fixture failed to launch or its identity did not match: " + details)
    }

    static func standaloneTests() async throws {
        let output = try readCommand("/bin/sh", ["-c", "/bin/sleep 60 </dev/null >/dev/null 2>&1 & echo $!"])
        guard let pid = pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw VerificationFailure(description: "detached fixture did not yield a PID")
        }
        var fixture: ProcessTarget?
        // The shell can leave before its child has become sleep; exec changes the path and PID version.
        for _ in 0..<20 {
            if let record = ProcessRecord.read(pid), record.parent == 1, record.path == "/bin/sleep" {
                fixture = ProcessTarget.capture(record)
                if fixture != nil { break }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let fixture else { throw VerificationFailure(description: "detached fixture was not eligible for PID-version signaling") }
        let wrongToken = ProcessAuditIdentity(pid: fixture.audit.pid, uid: fixture.audit.uid,
                                              version: fixture.audit.version &+ 1)
        let wrong = ProcessTarget(process: fixture.process, path: fixture.path, audit: wrongToken)
        let blocked = await wrong.request()
        print("ISOLATED_STALE_RESULT \(blocked)")
        try check(blocked == .blocked("Süreç kimliği veya sahibi değişti.")
                  && ProcessRecord.read(pid)?.identity == fixture.process,
                  "PID-version mismatch leaves the isolated independent process running")
        let closed = await fixture.request()
        try check(closed == .closed && ProcessRecord.read(pid) == nil,
                  "normal identity-bound SIGTERM exits only the detached test process")
    }

    @MainActor
    static func discover() {
        let apps = NSWorkspace.shared.runningApplications.compactMap(WorkspaceApp.init)
        let sample = ApplicationSample.collect(apps: apps, frontmost: nil, heldForeground: nil,
                                               lastForeground: [:], protectedIDs: [], previous: nil)
        let records = ProcessRecord.collect()
        let compared = ApplicationSample.collect(apps: apps, frontmost: nil, heldForeground: nil,
                                                 lastForeground: [:], protectedIDs: [], previous: sample, records: records)
        let rows = compared.allProcesses
        let visible = Set(rows.map(\.id.pid))
        let native = (try? readCommand("/bin/ps", ["-axo", "pid=,uid=,ruid=,stat="])) ?? ""
        let psPIDs = Set(native.split(separator: "\n").compactMap { line -> pid_t? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 4, fields[3].first != "Z",
                  UInt32(fields[1]) == getuid() || UInt32(fields[2]) == getuid() else { return nil }
            return pid_t(fields[0])
        })
        let missingLive = psPIDs.subtracting(visible).filter { ProcessRecord.read($0) != nil }
        print("COVERAGE kernel=\(records.count) view=\(visible.count) sameUIDPS=\(psPIDs.count) stableMissing=\(missingLive.count)")
        print("COVERAGE_BACKGROUND manual=\(compared.background.filter { $0.target != nil }.count)")
        print("COVERAGE_CLAUDE_CHILDREN manual=\(compared.rows.filter { $0.app.name == "Claude" }.flatMap(\.tree).filter { $0.depth > 0 && $0.target != nil }.count)")
        for suggestion in compared.suggestions { print("SUGGESTION \(suggestion.target.label)") }
        print("DISCOVERY tracked=\(rows.count) background=\(sample.background.count)")
        for role in [ProcessRole.matlab, .matlabEngine, .claude, .codex, .chatGPT, .python, .node, .mcp, .shell] {
            let matching = rows.filter { $0.context.role == role }
            print("ROLE \(role.rawValue) count=\(matching.count)")
            if role == .matlab || role == .matlabEngine {
                for row in matching {
                    print("MATLAB pid=\(row.id.pid) ppid=\(row.record.parent) footprint=\(row.record.counters?.footprint ?? 0) background=\(sample.background.contains { $0.id == row.id }) searchable=\(sample.allProcesses.contains { $0.matches(String(row.id.pid)) }) manual=\(row.target != nil)")
                }
            }
        }
        for row in sample.rows where row.app.bundleID.lowercased() == "com.google.chrome"
            || Policy.isChatGPT(row.app.bundleID, name: row.app.name, path: row.app.bundlePath) {
            print("APP \(row.app.name) activationProhibited=\(row.app.prohibited) primary=\(row.app.isPrimaryApplication) recommendation=\(row.recommendation.kind.title)")
        }
    }

    static func measure(pid: pid_t, seconds: Int) async throws {
        guard let info = ProcessRecord.bsdInfo(pid), let path = ProcessRecord.executablePath(pid),
              path.hasSuffix("/Memory.app/Contents/MacOS/Memory"), let start = ProcessRecord.counters(pid) else {
            throw VerificationFailure(description: "Memory app counters unavailable")
        }
        let identity = ProcessRecord.identity(info)
        let clock = ContinuousClock()
        let startTime = clock.now
        var samples = [start.footprint]
        for _ in 0..<seconds {
            try await Task.sleep(for: .seconds(1))
            guard let live = ProcessRecord.bsdInfo(pid), ProcessRecord.identity(live) == identity,
                  let counters = ProcessRecord.counters(pid) else {
                throw VerificationFailure(description: "Memory process changed during sampling")
            }
            samples.append(counters.footprint)
        }
        guard let end = ProcessRecord.counters(pid) else { throw VerificationFailure(description: "no final sample") }
        let duration = startTime.duration(to: clock.now).components
        let wall = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let cpu = Double(end.cpu - start.cpu) / 1e9 / wall * 100
        let mean = Double(samples.reduce(0, +)) / Double(samples.count)
        print(String(format: "PERF wall=%.2fs samples=%d avgCPU=%.4f%% meanFootprint=%.3fMB peakFootprint=%.3fMB",
                     wall, samples.count, cpu, mean / 1e6, Double(samples.max()!) / 1e6))
    }
}
