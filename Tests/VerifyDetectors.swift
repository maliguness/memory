import Darwin
import Foundation

/// Synthetic processes, classified by the real identification engine and watched by a real ledger.
private final class World {
    let home: String
    let start = SuspendingClock.now
    var records: [ProcessRecord] = []
    var arguments: [pid_t: [String]] = [:]
    var assertions: [pid_t: Set<String>] = [:]
    var signalsRead: Set<pid_t> = []
    var responsible: [pid_t: pid_t] = [:]
    var containers: OpenResources?
    var machines: OpenResources?
    let containerQuery = ResourceQuery()
    let machineQuery = ResourceQuery()
    var containerQueries = 0
    var machineQueries = 0
    private var cpu: [pid_t: UInt64] = [:]
    let ledger = ActivityLedger(hasExited: { _ in false })
    private(set) var engine: IdentityEngine!
    private(set) var detectors: TaskDetectors!

    init() throws {
        // Short, so that a socket under it fits in a socket address.
        let temporary = NSTemporaryDirectory() + "d\(UInt32.random(in: 0...0xFF_FFFF))"
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
        home = realpath(temporary, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? temporary

        var identity = IdentityEngine.Environment()
        identity.arguments = { [unowned self] pid, _ in arguments[pid] ?? [] }
        identity.workingDirectory = { _ in nil }
        identity.identity = { [unowned self] pid in records.first { $0.identity.pid == pid }?.identity }
        identity.hasExited = { _ in true }
        identity.ports = { _ in nil }
        identity.responsible = { _ in nil }
        identity.access = { .standard }
        engine = IdentityEngine(home: home, environment: identity)

        var environment = TaskDetectors.Environment()
        environment.info = { [unowned self] in engine.info(for: $0) }
        environment.activity = { [unowned self] in ledger.activity(for: $0) }
        environment.signals = { [unowned self] identity in
            signalsRead.contains(identity.pid) ? ProcessSignals(measuredAt: start + .seconds(60),
                assertions: assertions[identity.pid] ?? [], descriptors: nil, listening: nil, terminal: nil) : nil
        }
        environment.responsible = { [unowned self] in responsible[$0] }
        environment.containers = { [unowned self] in containerQueries += 1; return containers }
        environment.machines = { [unowned self] in machineQueries += 1; return machines }
        environment.containerQuery = containerQuery
        environment.machineQuery = machineQuery
        environment.date = { Date(timeIntervalSince1970: 1_000.6 + 720) }
        detectors = TaskDetectors(home: home, environment: environment)
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    @discardableResult
    func add(_ pid: pid_t, _ path: String, parent: pid_t = 1, _ arguments: [String] = []) -> ProcessIdentity {
        let identity = ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 1_000, startMicros: 0)
        records.append(ProcessRecord(identity: identity, parent: parent, flags: 0, path: path,
                                     name: (path as NSString).lastPathComponent, counters: nil))
        self.arguments[pid] = [path] + arguments
        if arguments.first?.hasPrefix("npm ") == true { self.arguments[pid] = arguments }
        return identity
    }

    func session(_ pid: pid_t, _ fields: String) {
        let folder = home + "/.claude/sessions"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let text = #"{"pid":\#(pid),"procStart":"Thu Jan  1 00:16:40 1970","startedAt":1000500,"kind":"interactive",\#(fields)}"#
        try? Data(text.utf8).write(to: URL(fileURLWithPath: folder + "/\(pid).json"))
    }

    /// One reading of every process at `seconds`; the busy ones have used a tenth of a core since.
    func watch(_ seconds: Int, busy: Set<pid_t> = []) {
        let readings = records.map { record in
            let pid = record.identity.pid
            if busy.contains(pid) { cpu[pid, default: 0] += 6_000_000_000 }
            return ProcessRecord(identity: record.identity, parent: record.parent, flags: 0, path: record.path,
                                 name: record.name,
                                 counters: ProcessCounters(footprint: 1, cpu: cpu[pid, default: 0],
                                                           diskRead: 0, diskWrite: 0))
        }
        ledger.observe(readings, at: start + .seconds(seconds))
    }

    /// Two readings a minute apart, then an evaluation.
    func evaluate(busy: Set<pid_t> = []) -> [DetectorReport] {
        engine.observe(records)
        watch(0)
        watch(60, busy: busy)
        return observe(60)
    }

    func observe(_ seconds: Int) -> [DetectorReport] {
        detectors.observe(records, at: start + .seconds(seconds))
    }
}

private extension [DetectorReport] {
    func verdict(_ detector: Detector, _ pid: pid_t? = nil) -> Verdict? {
        first { $0.detector == detector && (pid == nil || $0.subject?.pid == pid) }?.verdict
    }
    func shows(_ detector: Detector, _ state: TaskState, _ evidence: EvidenceClass, _ pid: pid_t? = nil) -> Bool {
        verdict(detector, pid).map { $0.state == state && $0.evidence == evidence && !$0.why.isEmpty } == true
    }
}

/// `check` takes a closure that cannot throw; here the condition is built first.
private func expect(_ condition: Bool, _ message: String) throws {
    try check(condition, message)
}

private let claudePath = "/opt/bin/claude"
private let nodePath = "/usr/local/bin/node"
private let pythonPath = "/usr/local/bin/python3"
private let xcode = "/Applications/Xcode.app/Contents"
private let parallelsClient = "/Applications/Parallels Desktop.app/Contents/MacOS/prl_client_app"
private let dockerBackend = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
private let chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

extension Verify {
    static func detectorSessionTests() throws {
        func claude(_ fields: String?, busy: Set<pid_t> = [], child: (String, [String])? = nil,
                    grandchild: (String, [String])? = nil, unwatched: Bool = false) throws -> [DetectorReport] {
            let world = try World()
            world.add(10, claudePath)
            if let child { world.add(11, child.0, parent: 10, child.1) }
            if let grandchild { world.add(12, grandchild.0, parent: 11, grandchild.1) }
            if let fields { world.session(10, fields) }
            guard unwatched else { return world.evaluate(busy: busy) }
            world.engine.observe(world.records)
            return world.observe(60)
        }
        let idle = #""status":"idle","statusUpdatedAt":1000600"#
        let server = (nodePath, ["npm exec chrome-devtools-mcp@latest"])

        let waiting = try claude(idle, child: server)
        try expect(waiting.shows(.claudeCode, .waiting, .indirect, 10)
                    && waiting.verdict(.claudeCode)?.why.contains("12 dakikadır") == true,
                  "an idle session with quiet helpers is waiting, and says for how long")
        try expect(try claude(#""status":"busy""#).shows(.claudeCode, .working, .indirect),
                  "a busy session is working even while quiet")
        try expect(try claude(idle, busy: [11], child: server).shows(.claudeCode, .working, .indirect),
                  "activity under an idle session counts as working")
        try expect(try claude(idle, child: ("/bin/zsh", [])).shows(.claudeCode, .working, .reliable),
                  "an open command under an idle session is work in progress")
        try expect(try claude(idle, child: ("/bin/zsh", []), grandchild: server).shows(.claudeCode, .waiting, .indirect),
                  "a shell that only starts an MCP server is not a command")
        try expect(try claude(idle, unwatched: true).shows(.claudeCode, .unknown, .unverifiable),
                  "an idle record without watched activity stays unknown")
        let unreadable = [nil, #""status":"compacting""#, #""status":7"#, #""status":"idle","x":"#]
        try expect(try unreadable.allSatisfy {
            try claude($0).shows(.claudeCode, .unknown, .unverifiable)
        }, "a missing, unknown or broken status is unknown, never waiting")
        try expect(try claude(nil, busy: [10]).shows(.claudeCode, .working, .indirect),
                  "activity alone can show work")
        try expect(try claude(#""status":"idle","statusUpdatedAt":-5"#).verdict(.claudeCode)?.why
                    .contains("dakika") == false, "an impossible time is left out")

        let world = try World()
        let identity = world.add(10, claudePath)
        world.session(10, idle)
        let sources = IdentitySources(home: world.home)
        let other = ProcessIdentity(pid: 10, uid: getuid(), startSeconds: 2_000, startMicros: 0)
        try expect(sources.claudeState(identity)?.status == .idle && sources.claudeState(other) == nil,
                  "a session record left by an earlier process with the PID says nothing")

        let codex = try World()
        codex.add(20, "/usr/local/bin/codex")
        try expect(codex.evaluate().shows(.codex, .unknown, .unverifiable), "a quiet Codex is unknown, not waiting")
        let working = try World()
        working.add(20, "/usr/local/bin/codex")
        working.add(21, "/bin/zsh", parent: 20)
        try expect(working.evaluate(busy: [21]).shows(.codex, .working, .indirect), "activity under Codex is work")

        let matlab = "/Applications/MATLAB_R2026b.app/bin/maca64/MATLAB"
        let desktop = try World()
        desktop.add(30, matlab)
        desktop.add(31, matlab, ["-batch", "run"])
        let both = desktop.evaluate()
        try expect(both.shows(.matlab, .waiting, .indirect, 30) && both.shows(.matlab, .working, .reliable, 31),
                  "a quiet MATLAB desktop is waiting, a batch run is working")
        let pool = try World()
        pool.add(30, matlab)
        pool.add(32, matlab, ["-dmlworker"])
        let busy = pool.evaluate(busy: [32])
        try expect(busy.shows(.matlab, .working, .indirect, 30), "a busy pool worker keeps the desktop working")
        let idlePool = try World()
        idlePool.add(32, matlab, ["-dmlworker"])
        try expect(idlePool.evaluate().shows(.matlab, .unknown, .unverifiable), "a quiet pool worker is unknown")
    }

    static func detectorProductTests() throws {
        let parallels = try World()
        parallels.add(40, "/Applications/Parallels Desktop.app/Contents/MacOS/prl_naptd")
        try expect(parallels.evaluate().verdict(.parallels) == nil && parallels.machineQueries == 0,
                  "background services alone neither query nor report Parallels")
        parallels.add(41, parallelsClient)
        parallels.machines = OpenResources(running: 2, paused: 0)
        let open = parallels.evaluate()
        try expect(open.shows(.parallels, .unknown, .unverifiable) && parallels.machineQueries == 1
                    && open.first?.resources == OpenResources(running: 2, paused: 0),
                   "a running but quiet virtual machine is unknown, and is named in the report")
        parallels.machines = OpenResources(running: 0, paused: 0)
        parallels.watch(119)
        try expect(parallels.observe(119).first?.resources?.running == 2 && parallels.machineQueries == 1,
                   "the answer is kept for a minute")
        parallels.watch(121)
        try expect(parallels.observe(121).shows(.parallels, .waiting, .indirect) && parallels.machineQueries == 2,
                   "then it is asked again: no virtual machine and quiet is waiting")
        let client = parallels.records.removeLast()
        try expect(parallels.observe(130).verdict(.parallels) == nil, "a closed product is not reported")
        parallels.records.append(client)
        try expect(parallels.observe(140).shows(.parallels, .waiting, .indirect) && parallels.machineQueries == 3,
                   "back again it is asked anew, not answered from before")

        func machine(_ resources: OpenResources?, busy: Set<pid_t> = []) throws -> (World, [DetectorReport]) {
            let world = try World()
            world.add(41, parallelsClient)
            world.machines = resources
            return (world, world.evaluate(busy: busy))
        }
        try expect(try machine(OpenResources(running: 0, paused: 1)).1.shows(.parallels, .unknown, .unverifiable),
                   "a paused virtual machine is neither working nor waiting")
        try expect(try machine(OpenResources(running: 1, paused: 0), busy: [41]).1
                    .shows(.parallels, .working, .indirect), "activity makes it working, as an inference")
        try expect(try machine(nil).1.shows(.parallels, .unknown, .unverifiable), "a failed VM query is unknown")
        let (held, _) = try machine(OpenResources(running: 1, paused: 0))
        try expect(held.detectors.reports(at: held.start + .seconds(400)).first.map {
            $0.verdict.state == .unknown && $0.resources == OpenResources(running: 1, paused: 0)
        } == true, "an old evaluation still says that a machine was running")

        func docker(_ running: Int?, paused: Int = 0, busy: Set<pid_t> = [],
                    owner: pid_t = 50) throws -> (World, [DetectorReport]) {
            let world = try World()
            world.add(50, dockerBackend)
            world.add(51, "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/"
                + "com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine")
            world.responsible[51] = owner
            world.containers = running.map { OpenResources(running: $0, paused: paused) }
            return (world, world.evaluate(busy: busy))
        }
        let three = try docker(3).1
        try expect(three.shows(.docker, .unknown, .unverifiable) && three.first?.resources?.running == 3,
                   "open but quiet containers are unknown, and counted in the report")
        try expect(try docker(3, busy: [50]).1.shows(.docker, .working, .indirect), "busy containers are working")
        try expect(try docker(0, paused: 1).1.shows(.docker, .unknown, .unverifiable),
                   "a paused container is never waiting")
        try expect(try docker(0).1.shows(.docker, .waiting, .indirect), "no container and quiet is waiting")
        try expect(try docker(0, busy: [51]).1.shows(.docker, .working, .indirect),
                  "Docker's own virtual machine counts, as image builds run there")
        try expect(try docker(0, busy: [51], owner: 999).1.shows(.docker, .waiting, .indirect),
                  "another program's virtual machine does not")
        try expect(try docker(nil).1.shows(.docker, .unknown, .unverifiable), "a failed container query is unknown")
        let none = try World()
        none.add(52, "/bin/sleep")
        try expect(none.evaluate().isEmpty && none.containerQueries == 0 && none.machineQueries == 0,
                  "without the products nothing is queried or reported")

        let app = xcode + "/MacOS/Xcode"
        let service = xcode + "/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/"
            + "Contents/MacOS/SWBBuildService"
        let clang = xcode + "/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
        func build(_ extra: [(pid_t, String, pid_t)], busy: Set<pid_t> = []) throws -> [DetectorReport] {
            let world = try World()
            world.add(60, app)
            world.add(61, service, parent: 60)
            for (pid, path, parent) in extra { world.add(pid, path, parent: parent) }
            return world.evaluate(busy: busy)
        }
        try expect(try build([]).shows(.xcode, .waiting, .indirect), "an idle build service is not a build")
        try expect(try build([(62, clang, 61)]).shows(.xcode, .working, .reliable), "a compiler is a build")
        try expect(try build([(62, "/bin/sh", 61)]).shows(.xcode, .working, .reliable), "so is a build script")
        try expect(try build([(63, xcode + "/SharedFrameworks/LLDB.framework/Versions/A/Resources/debugserver", 1)])
                    .shows(.xcode, .working, .reliable), "a debugger is work")
        try expect(try build([(64, "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/launchd_sim", 1)])
                    .shows(.xcode, .unknown, .unverifiable), "a booted simulator is never called waiting")
        try expect(try build([], busy: [60]).shows(.xcode, .working, .indirect), "a busy Xcode is working")

        func chrome(_ held: Set<String>, read: Bool = true, busy: Set<pid_t> = []) throws -> [DetectorReport] {
            let world = try World()
            world.add(70, chromePath)
            world.add(71, "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/"
                + "Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
                      parent: 70, ["--type=renderer"])
            world.assertions[71] = held
            if read { world.signalsRead = [70, 71] }
            return world.evaluate(busy: busy)
        }
        try expect(try chrome(["NoIdleSleepAssertion"]).shows(.chrome, .working, .reliable),
                  "a sleep assertion is work")
        try expect(try chrome(["UserIsActive"]).shows(.chrome, .waiting, .indirect)
                    && chrome([]).verdict(.chrome)?.why.contains("1 sayfa") == true,
                  "a quiet Chrome holding nothing is waiting")
        try expect(try chrome([], read: false).shows(.chrome, .unknown, .unverifiable),
                  "without its signals Chrome is unknown")
        let crash = try World()
        crash.add(72, "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/"
            + "Helpers/chrome_crashpad_handler")
        try expect(crash.evaluate().verdict(.chrome) == nil, "a left-over crash reporter is not Chrome")
    }

    static func detectorRuntimeTests() throws {
        let world = try World()
        world.add(80, nodePath, ["npm run dev"])
        world.add(81, pythonPath, ["sync.py"])
        world.add(82, pythonPath, ["-m", "pip", "install", "x"])
        world.add(83, pythonPath, ["-m", "ipykernel_launcher"])
        world.add(84, pythonPath, ["crunch.py"])
        world.add(85, nodePath, ["npm run build"])
        let reports = world.evaluate(busy: [84])
        try expect(reports.shows(.runtime, .waiting, .indirect, 80) && reports.shows(.runtime, .waiting, .indirect, 83),
                  "a quiet server or notebook is waiting")
        try expect(reports.shows(.runtime, .unknown, .unverifiable, 81)
                    && reports.shows(.runtime, .unknown, .unverifiable, 85),
                  "a quiet script or build is unknown, never waiting")
        try expect(reports.shows(.runtime, .working, .reliable, 82) && reports.shows(.runtime, .working, .indirect, 84),
                  "an install and a busy script are working")

        let stale = world.detectors.reports(at: world.start + .seconds(60 + 151))
        try expect(stale.count == reports.count
                    && stale.allSatisfy { $0.verdict.state == .unknown && $0.verdict.evidence == .unverifiable }
                    && world.detectors.reports(at: world.start + .seconds(61)).map(\.verdict) == reports.map(\.verdict),
                  "an old evaluation reads as unknown")
        try expect(world.observe(60 + 151).shows(.runtime, .unknown, .unverifiable, 80),
                  "a server whose counters are no longer read is unknown")
        try expect(world.observe(60 + 100).shows(.runtime, .working, .indirect, 84)
                    && world.observe(60 + 121).verdict(.runtime, 84)?.state != .working,
                  "recent activity counts for two minutes")

        let brief = try World()
        brief.add(80, nodePath, ["npm run dev"])
        brief.engine.observe(brief.records)
        brief.watch(0)
        brief.watch(30)
        try expect(brief.observe(30).shows(.runtime, .unknown, .unverifiable, 80),
                  "half a minute of quiet is too short to call it")
    }

    /// The cache the panel's queries and the detectors share.
    static func detectorQueryTests() throws {
        let world = try World()
        world.add(50, dockerBackend)
        world.containers = OpenResources(running: 0, paused: 0)
        world.engine.observe(world.records)
        world.watch(0)
        world.watch(60)
        var panelQueries = 0
        func panel(_ seconds: Int, _ resources: OpenResources?) {
            _ = world.containerQuery.record(at: world.start + .seconds(seconds), otherwise: 0) { () -> (Int, OpenResources?) in
                panelQueries += 1
                return (0, resources)
            }
        }
        panel(50, OpenResources(running: 2, paused: nil))
        let fresh = world.observe(60)
        try expect(world.containerQueries == 0 && fresh.first?.resources == OpenResources(running: 2, paused: nil),
                   "a recent panel answer is used, and the detectors ask nothing")
        panel(70, OpenResources(running: 0, paused: nil))
        let partial = world.observe(80)
        try expect(world.containerQueries == 0 && partial.shows(.docker, .unknown, .unverifiable),
                   "the panel does not count paused containers, so its zero is not waiting")
        panel(90, nil)
        let failed = world.observe(100)
        try expect(world.containerQueries == 0 && failed.first?.resources == nil,
                   "a failed panel query is not repeated by the detectors")
        world.watch(151)
        try expect(world.observe(151).shows(.docker, .waiting, .indirect) && world.containerQueries == 1,
                   "after a minute without one the detectors ask themselves")
        panel(152, OpenResources(running: 1, paused: nil))
        try expect(panelQueries == 4, "the panel asks whenever it chooses, whatever the detectors know")
        panel(100, OpenResources(running: 9, paused: nil))
        try expect(world.observe(160).first?.resources?.running == 1, "an older answer does not replace a newer one")

        let busy = try World()
        busy.add(50, dockerBackend)
        var during: [DetectorReport] = []
        _ = busy.containerQuery.record(at: busy.start, otherwise: 0) { () -> (Int, OpenResources?) in
            during = busy.evaluate()
            return (0, nil)
        }
        try expect(busy.containerQueries == 0 && during.first?.resources == nil,
                   "while the panel is asking the detectors do not")

        // The panel meeting a detector's query that is under way.
        let shared = ResourceQuery()
        let now = SuspendingClock.now
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let asked = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var under = 0, most = 0
        func count(_ change: Int) {
            lock.lock()
            under += change
            most = max(most, under)
            lock.unlock()
        }
        Thread.detachNewThread {
            _ = shared.latest(at: now) {
                count(1)
                started.signal()
                release.wait()
                count(-1)
                return OpenResources(running: 1, paused: 0)
            }
            done.signal()
        }
        _ = started.wait(timeout: .now() + 5)
        var ran = false
        let given = shared.record(patience: 0.05, otherwise: -1) { () -> (Int, OpenResources?) in
            ran = true
            return (7, nil)
        }
        try expect(given == -1 && !ran, "a query that does not end is not joined by a second one")
        var answered = 0
        Thread.detachNewThread {
            answered = shared.record(otherwise: -1) { () -> (Int, OpenResources?) in
                count(1)
                asked.signal()
                count(-1)
                return (7, OpenResources(running: 3, paused: nil))
            }
            done.signal()
        }
        try expect(asked.wait(timeout: .now() + 0.2) == .timedOut, "the panel does not ask beside a detector")
        release.signal()
        let ended = [done.wait(timeout: .now() + 5), done.wait(timeout: .now() + 5)]
        try expect(ended == [.success, .success] && answered == 7 && most == 1,
                   "then it asks for itself and has its own, newer answer")
        var later = 0
        let kept = shared.latest(at: SuspendingClock.now + .seconds(59)) { later += 1; return nil }
        try expect(kept == OpenResources(running: 3, paused: nil) && later == 0,
                   "for a minute after any caller's query the detectors do not ask")

        // The product closing while it is being asked about.
        let closing = ResourceQuery()
        let began = DispatchSemaphore(value: 0), answerNow = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var late: OpenResources? = OpenResources(running: 9, paused: 0)
        Thread.detachNewThread {
            late = closing.latest(at: now) {
                began.signal()
                answerNow.wait()
                return OpenResources(running: 2, paused: 0)
            }
            finished.signal()
        }
        _ = began.wait(timeout: .now() + 5)
        closing.forget()
        var extra = 0
        _ = closing.latest(at: now) { extra += 1; return nil }
        try expect(extra == 0, "forgetting does not let a second query run beside the first")
        answerNow.signal()
        _ = finished.wait(timeout: .now() + 5)
        let renewed = closing.latest(at: now + .seconds(1)) { extra += 1; return OpenResources(running: 0, paused: 0) }
        try expect(late == nil && extra == 1 && renewed == OpenResources(running: 0, paused: 0),
                   "an answer to a query started before the product closed is dropped")

        let dropped = closing.record(otherwise: -1) { () -> (Int, OpenResources?) in
            closing.forget()
            return (7, OpenResources(running: 0, paused: 0))
        }
        var again = 0
        _ = closing.latest(at: now + .seconds(2)) { again += 1; return nil }
        try expect(dropped == -1 && again == 1,
                   "the panel gets no answer either when the product closed while it was asking")

        let status = ParallelsStatus.resources
        try expect(status("running paused stopped") == OpenResources(running: 1, paused: 1)
                    && status("stopped suspended") == OpenResources(running: 0, paused: 0)
                    && status("") == nil && status(" \n") == nil && status("odd") == nil,
                   "running and paused virtual machines are told apart, and no listing is not none")
        guard case .unknown = ParallelsStatus.parse(""), case .knownNoRunning = ParallelsStatus.parse("stopped\n")
        else { throw VerificationFailure(description: "an empty listing must read as unknown") }
        print("PASS the panel reads an empty listing as unknown")
    }

    /// The real client against a socket of our own.
    static func detectorDockerSocketTests() throws {
        func answer(_ body: String, status: String = "200 OK", headers: String = "") -> Data {
            Data("HTTP/1.0 \(status)\r\n\(headers)Content-Type: application/json\r\n\r\n\(body)".utf8)
        }
        let two = #"[{"Id":"a","State":"running","Labels":{"k":"v"}},{"Id":"b","State":"paused"}]"#
        let split = OpenResources(running: 1, paused: 1)
        try expect(DockerSocket.containers(in: answer("[]")) == OpenResources(running: 0, paused: 0)
                    && DockerSocket.containers(in: answer(two)) == split
                    && DockerSocket.containers(in: answer(two, headers: "Content-Length: \(two.utf8.count)\r\n")) == split
                    && DockerSocket.containers(in: answer(#"[{"Id":"c"}]"#)) == OpenResources(running: 1, paused: 0),
                  "the containers in an answer are counted by state")
        let refused = [answer("[]", status: "500 Internal Server Error"), answer(#"{"message":"x"}"#),
                       answer("[1,2]"), answer("[{"), answer(""), Data("[]".utf8), Data(),
                       answer(two, headers: "Content-Length: 999\r\n"),
                       answer("2\r\n[]\r\n0\r\n\r\n", headers: "Transfer-Encoding: chunked\r\n")]
        try expect(refused.allSatisfy { DockerSocket.containers(in: $0) == nil }
                    && DockerSocket.containers(in: answer("[]"), requiringLength: true) == nil,
                  "an error, another shape or a cut-off answer is no count")

        let world = try World()
        let path = world.home + "/.docker/run/docker.sock"
        try expect(DockerSocket.openContainers(home: world.home) == nil, "no socket, no answer")
        try FileManager.default.createDirectory(atPath: world.home + "/.docker/run", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: path))
        try expect(DockerSocket.openContainers(home: world.home) == nil, "a plain file is not a socket")
        unlink(path)

        /// Serves one connection; keeps it open unless `closes`.
        func serve(_ response: Data?, closes: Bool = true) throws
        -> (result: OpenResources?, request: String, took: Duration) {
            unlink(path)
            let listener = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard path.utf8.count < 104, bound == 0, listen(listener, 1) == 0 else {
                throw VerificationFailure(description: "no test socket")
            }
            var request = ""
            let served = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let connection = accept(listener, nil, nil)
                var buffer = [UInt8](repeating: 0, count: 1_024)
                let count = recv(connection, &buffer, buffer.count, 0)
                request = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
                served.signal()
                response?.withUnsafeBytes { _ = send(connection, $0.baseAddress, $0.count, 0) }
                if !closes { release.wait() }
                close(connection)
                done.signal()
            }
            var result: OpenResources?
            let took = ContinuousClock().measure { result = DockerSocket.openContainers(home: world.home) }
            _ = served.wait(timeout: .now() + 5)
            release.signal()
            _ = done.wait(timeout: .now() + 5)
            close(listener)
            return (result, request, took)
        }
        let closed = try serve(answer(two))
        try expect(closed.result == split && closed.request.hasPrefix("GET /containers/json HTTP/1.0\r\n"),
                  "one GET over the socket gives the count")
        let open = try serve(answer(two, headers: "Content-Length: \(two.utf8.count)\r\n"), closes: false)
        try expect(open.result == split && open.took < .milliseconds(500), "a kept-open connection is not waited out")
        let silent = try serve(nil, closes: false)
        try expect(silent.result == nil && silent.took < .seconds(2), "a silent daemon times out with no answer")
        try expect(try serve(Data("nonsense".utf8)).result == nil, "an unreadable answer gives no count")
    }

    /// An isolated server of our own, through identification, ledger and signals to a verdict.
    static func detectorLiveTests() async throws {
        let world = try World()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", "--bind", "127.0.0.1", "0"]
        process.currentDirectoryURL = URL(fileURLWithPath: world.home)
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        var environment = IdentityEngine.Environment()
        environment.access = { .standard }
        let signals = SignalLedger()
        environment.ports = { signals.signals(for: $0)?.listening }
        let engine = IdentityEngine(home: world.home, environment: environment)
        var record: ProcessRecord?
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(100))
            record = ProcessRecord.read(process.processIdentifier)
            guard let record, record.executableName.lowercased() == "python" else { continue }
            signals.observe([record])
            if signals.signals(for: record.identity)?.listening?.isEmpty == false { break }
        }
        guard let first = record else { throw VerificationFailure(description: "no python server") }
        // Start-up work has to be over before the first reading.
        try await Task.sleep(for: .seconds(1))
        engine.observe([first])
        let ledger = ActivityLedger()
        let start = SuspendingClock.now
        ledger.observe([ProcessRecord.read(process.processIdentifier) ?? first], at: start)
        try await Task.sleep(for: .seconds(1))
        let later = ProcessRecord.read(process.processIdentifier) ?? first
        ledger.observe([later], at: start + .seconds(60))

        var detection = TaskDetectors.Environment()
        detection.info = { engine.info(for: $0) }
        detection.activity = { ledger.activity(for: $0) }
        let verdict = TaskDetectors(home: world.home, environment: detection)
            .observe([later], at: start + .seconds(60)).first?.verdict
        try expect(verdict?.state == .waiting && verdict?.why.hasPrefix("Port ") == true,
                  "a real idle server is waiting on its port (\(verdict?.why ?? "none"))")
    }

    /// What the detectors say about this Mac after a minute. No names, paths or arguments.
    static func detectorCoverage() async throws {
        var identity = IdentityEngine.Environment()
        identity.access = { .standard }
        let engine = IdentityEngine(environment: identity)
        var environment = TaskDetectors.Environment()
        environment.info = { engine.info(for: $0) }
        let detectors = TaskDetectors(environment: environment)
        var reports: [DetectorReport] = []
        var cost = Duration.zero
        for round in 0..<2 {
            if round > 0 { try await Task.sleep(for: .seconds(61)) }
            let records = ProcessRecord.collect()
            ActivityLedger.shared.observe(records.values, present: UserPresence.current())
            SignalLedger.shared.observe(records.values)
            engine.observe(records.values)
            cost = ContinuousClock().measure { reports = detectors.observe(records.values) }
        }
        for detector in Detector.allCases {
            let group = reports.filter { $0.detector == detector }
            let verdicts = Dictionary(grouping: group, by: \.verdict.why)
            for (why, same) in verdicts.sorted(by: { $0.key < $1.key }) {
                print("DETECT \(detector.rawValue) count=\(same.count) \(same[0].verdict.state.rawValue)/"
                      + "\(same[0].verdict.evidence.rawValue) \(why)")
            }
        }
        print("COST lastEvaluation=\(cost) reports=\(reports.count)")
    }
}
