import Darwin
import Foundation

// Whether the known kinds of task are running. Engine only: nothing here feeds the interface,
// recommendations, protection or termination.

enum Detector: String, CaseIterable {
    case claudeCode, codex, matlab, parallels, docker, xcode, chrome, runtime
}

enum TaskState: String { case working, waiting, unknown }

/// reliable: seen directly. indirect: inferred. unverifiable: cannot be told.
enum EvidenceClass: String { case reliable, indirect, unverifiable }

/// Only these shapes can be made: a wait is never more than an inference, and unknown is not waiting.
struct Verdict: Equatable {
    let state: TaskState
    let evidence: EvidenceClass
    let why: String

    private init(_ state: TaskState, _ evidence: EvidenceClass, _ why: String) {
        self.state = state
        self.evidence = evidence
        self.why = why
    }

    static func working(_ why: String) -> Self { Self(.working, .reliable, why) }
    static func seemsWorking(_ why: String) -> Self { Self(.working, .indirect, why) }
    static func waiting(_ why: String) -> Self { Self(.waiting, .indirect, why) }
    static func unknown(_ why: String) -> Self { Self(.unknown, .unverifiable, why) }
}

/// Virtual machines or containers that exist right now, whether or not they are doing anything.
struct OpenResources: Equatable {
    var running: Int
    /// nil when the query did not say.
    var paused: Int?
}

/// The latest answer about one product, shared by the panel's queries and the detectors. One query
/// for a product runs at a time, and the detectors add none while there is a recent one.
final class ResourceQuery: @unchecked Sendable {
    static let containers = ResourceQuery()
    static let machines = ResourceQuery()
    /// Seconds.
    static let lifetime = 60.0
    /// Seconds the panel waits for a query under way. Every query gives up after one.
    static let patience = 2.0

    /// Guards everything below; signalled when a query ends. Not held while one runs.
    private let condition = NSCondition()
    private var answer: OpenResources?
    private var askedAt: SuspendingClock.Instant?
    private var busy = false
    /// Raised by `forget`: a query started before it has nothing left to say.
    private var generation = 0

    private func locked<Value>(_ body: () -> Value) -> Value {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    /// Not `current` when the product was forgotten after the query started: what the query said is
    /// then neither kept nor to be used.
    private func finish(_ result: OpenResources?, askedAt start: SuspendingClock.Instant,
                        generation started: Int) -> (current: Bool, answer: OpenResources?) {
        locked {
            busy = false
            condition.broadcast()
            guard started == generation else { return (false, nil) }
            keep(result, askedAt: start)
            return (true, answer)
        }
    }

    /// The panel's own query, as often as the panel chooses. One under way is waited for and then
    /// the panel still asks itself, so that its answer is as new and means the same as ever. If
    /// that one does not end, nothing is run. Then, and when the product is forgotten while the
    /// panel is asking, the answer is `otherwise`.
    func record<Status>(at start: SuspendingClock.Instant? = nil, patience: Double = ResourceQuery.patience,
                        otherwise: Status, _ query: () -> (Status, OpenResources?)) -> Status {
        let turn: Int? = locked {
            let deadline = Date(timeIntervalSinceNow: patience)
            while busy, condition.wait(until: deadline) {}
            guard !busy else { return nil }
            busy = true
            return generation
        }
        guard let turn else { return otherwise }
        let begun = start ?? .now
        let result = query()
        return finish(result.1, askedAt: begun, generation: turn).current ? result.0 : otherwise
    }

    /// The detectors' look: the kept answer while it is recent, nothing while a query is under way,
    /// and only otherwise a query of its own.
    func latest(at now: SuspendingClock.Instant, ask: () -> OpenResources?) -> OpenResources? {
        var turn = 0
        let kept: OpenResources?? = locked {
            if let askedAt, TaskDetectors.seconds(from: askedAt, to: now) < Self.lifetime { return .some(answer) }
            if busy { return .some(nil) }
            busy = true
            turn = generation
            return nil
        }
        if let kept { return kept }
        return finish(ask(), askedAt: now, generation: turn).answer
    }

    /// The product is gone: nothing said about it holds any more, and if it comes back it is asked
    /// at once. A query still under way keeps its turn, but its answer is dropped.
    func forget() {
        locked {
            answer = nil
            askedAt = nil
            generation += 1
        }
    }

    /// A query that started before the kept one does not replace it.
    private func keep(_ result: OpenResources?, askedAt start: SuspendingClock.Instant) {
        if let askedAt, start < askedAt { return }
        answer = result
        askedAt = start
    }
}

struct DetectorReport {
    let detector: Detector
    /// The session or process the report is about; nil when it is about a whole product.
    let subject: ProcessIdentity?
    let members: Set<ProcessIdentity>
    var verdict: Verdict
    /// For Parallels and Docker, apart from the verdict: what exists there. nil means not known,
    /// which is not none.
    var resources: OpenResources? = nil
    let measuredAt: SuspendingClock.Instant
}

/// Docker's own API over its local socket. One read-only request; no program is started.
enum DockerSocket {
    static let request = "GET /containers/json HTTP/1.0\r\nHost: docker\r\n\r\n"
    static let responseLimit = 1_048_576

    /// Containers that are running or restarting, and paused ones. nil when it could not be asked.
    static func openContainers(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                               timeout: Duration = .seconds(1)) -> OpenResources? {
        let path = home + "/.docker/run/docker.sock"
        var info = stat()
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard PathGuard(home: home).isOpen(path), path.utf8.count < capacity,
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return nil }
        let connection = socket(AF_UNIX, SOCK_STREAM, 0)
        guard connection >= 0 else { return nil }
        defer { close(connection) }
        var on: Int32 = 1
        guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(connection, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var owner = uid_t()
        var group = gid_t()
        guard connected == 0, getpeereid(connection, &owner, &group) == 0, owner == getuid(),
              request.withCString({ send(connection, $0, strlen($0), 0) }) == request.utf8.count else { return nil }

        let deadline = ContinuousClock.now + timeout
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while ContinuousClock.now < deadline, response.count <= responseLimit {
            var waiting = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 50) >= 0 || errno == EINTR else { return nil }
            let count = buffer.withUnsafeMutableBytes { recv(connection, $0.baseAddress, $0.count, 0) }
            if count > 0 { response.append(contentsOf: buffer[..<count]) }
            else if count == 0 { return containers(in: response) }
            else if errno != EAGAIN, errno != EINTR { return nil }
            // A server that keeps the connection open has still said how much it sends.
            if let found = containers(in: response, requiringLength: true) { return found }
        }
        return nil
    }

    /// The containers in the answer's array, by state, or nil for anything else.
    static func containers(in response: Data, requiringLength: Bool = false) -> OpenResources? {
        guard let split = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: response[response.startIndex..<split.lowerBound], as: UTF8.self)
            .lowercased().components(separatedBy: "\r\n")
        let status = head[0].split(separator: " ")
        guard status.count >= 2, status[0].hasPrefix("http/1."), status[1] == "200",
              !head.contains(where: { $0.hasPrefix("transfer-encoding:") }) else { return nil }
        let body = response[split.upperBound...]
        let length = head.first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
        if let length { guard body.count == length else { return nil } }
        else if requiringLength { return nil }
        return autoreleasepool {
            guard let list = (try? JSONSerialization.jsonObject(with: Data(body))) as? [[String: Any]] else { return nil }
            // A state that is not "paused", a missing one included, counts as running.
            let paused = list.filter { $0["State"] as? String == "paused" }.count
            return OpenResources(running: list.count - paused, paused: paused)
        }
    }
}

final class TaskDetectors: @unchecked Sendable {
    static let shared = TaskDetectors()

    /// Seconds. Activity this recent still counts as activity.
    static let recent = 120.0
    /// A process is called quiet only after being watched this long.
    static let watched = 55.0
    /// Readings older than this say nothing.
    static let staleAfter = 150.0
    /// Power assertions that ask the Mac to stay awake.
    static let wakeKinds: Set = ["PreventUserIdleSystemSleep", "PreventUserIdleDisplaySleep", "PreventSystemSleep",
                                 "NoIdleSleepAssertion", "NoDisplaySleepAssertion"]

    enum Load { case busy, quiet, unobserved }

    /// Missing or old readings are never quiet.
    static func load(_ activity: ProcessActivity?, at now: SuspendingClock.Instant) -> Load {
        guard let activity else { return .unobserved }
        if let active = activity.lastActiveAt, seconds(from: active, to: now) <= recent { return .busy }
        guard activity.cpu != nil, let read = activity.countersAt, seconds(from: read, to: now) <= staleAfter,
              seconds(from: activity.firstSeen, to: read) >= watched else { return .unobserved }
        return .quiet
    }

    struct Environment {
        var info: (ProcessIdentity) -> ProcessIdentityInfo? = { IdentityEngine.shared.info(for: $0) }
        var activity: (ProcessIdentity) -> ProcessActivity? = { ActivityLedger.shared.activity(for: $0) }
        var signals: (ProcessIdentity) -> ProcessSignals? = { SignalLedger.shared.signals(for: $0) }
        var responsible: (pid_t) -> pid_t? = ProtectionLedger.systemResponsible
        var containers: () -> OpenResources? = { DockerSocket.openContainers() }
        var machines: () -> OpenResources? = { ParallelsStatus.read().resources }
        var containerQuery = ResourceQuery.containers
        var machineQuery = ResourceQuery.machines
        var date: () -> Date = { Date() }
    }

    private let environment: Environment
    private let queue = DispatchQueue(label: "local.maligunes.Memory.detectors", qos: .utility)
    /// Held for a whole evaluation; `lock` only to hand over its result, so that readers never wait
    /// for an outside query.
    private let evaluating = NSLock()
    private let lock = NSLock()
    private var latest: [DetectorReport] = []
    // Confined to `evaluating`. Only Claude Code's session records are read here, never anything
    // the Full Disk Access permission covers.
    private let sources: IdentitySources

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
         environment: Environment = Environment()) {
        sources = IdentitySources(home: home)
        self.environment = environment
    }

    static func seconds(from start: SuspendingClock.Instant, to end: SuspendingClock.Instant) -> Double {
        let elapsed = start.duration(to: end).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    /// Evaluates off the caller's thread: an outside query can take a second.
    func enqueue(_ records: some Sequence<ProcessRecord>) {
        let records = Array(records)
        queue.async { self.observe(records) }
    }

    /// The last evaluation. One too old to speak for the present reads as unknown.
    func reports(at now: SuspendingClock.Instant = .now) -> [DetectorReport] {
        lock.lock()
        defer { lock.unlock() }
        return latest.map { report in
            guard Self.seconds(from: report.measuredAt, to: now) > Self.staleAfter else { return report }
            // What exists there stays in the report: it matters for as long as nothing newer is known.
            var report = report
            report.verdict = .unknown("Son gözlem eski; şu anki durum bilinmiyor.")
            return report
        }
    }

    /// Takes a full inventory, after the other ledgers have seen it.
    @discardableResult
    func observe(_ inventory: some Collection<ProcessRecord>,
                 at now: SuspendingClock.Instant = .now) -> [DetectorReport] {
        evaluating.lock()
        defer { evaluating.unlock() }
        let pass = Pass(inventory: inventory, environment: environment, now: now)
        var reports: [DetectorReport] = []
        func report(_ detector: Detector, _ subject: ProcessRecord?, _ members: [ProcessRecord], _ verdict: Verdict,
                    _ resources: OpenResources?) {
            reports.append(DetectorReport(detector: detector, subject: subject?.identity,
                                          members: Set(members.map(\.identity)), verdict: verdict,
                                          resources: resources, measuredAt: now))
        }
        claude(pass, report)
        codex(pass, report)
        matlab(pass, report)
        parallels(pass, report)
        docker(pass, report)
        xcode(pass, report)
        chrome(pass, report)
        runtimes(pass, report)
        lock.lock()
        latest = reports
        lock.unlock()
        return reports
    }

    // MARK: What is known of the processes

    private struct Pass {
        let records: [ProcessRecord]
        private var children: [pid_t: [ProcessRecord]] = [:]
        private var infos: [ProcessIdentity: ProcessIdentityInfo] = [:]
        let environment: Environment
        let now: SuspendingClock.Instant

        init(inventory: some Collection<ProcessRecord>, environment: Environment, now: SuspendingClock.Instant) {
            records = inventory.sorted { $0.identity.pid < $1.identity.pid }
            self.environment = environment
            self.now = now
            let byPID = Dictionary(records.map { ($0.identity.pid, $0) }, uniquingKeysWith: { first, _ in first })
            for record in records {
                infos[record.identity] = environment.info(record.identity)
                if let parent = record.parent(in: byPID) { children[parent.identity.pid, default: []].append(record) }
            }
        }

        func info(_ record: ProcessRecord) -> ProcessIdentityInfo? { infos[record.identity] }
        func family(_ record: ProcessRecord) -> ProcessFamily? { infos[record.identity]?.family }
        func children(of record: ProcessRecord) -> [ProcessRecord] { children[record.identity.pid] ?? [] }

        /// The roots and everything they started, each once. `skipping` leaves a branch out.
        func tree(_ roots: [ProcessRecord], skipping: (ProcessRecord) -> Bool = { _ in false }) -> [ProcessRecord] {
            var seen: Set<ProcessIdentity> = []
            var found: [ProcessRecord] = []
            var pending = roots
            while let record = pending.popLast() {
                guard !skipping(record), seen.insert(record.identity).inserted else { continue }
                found.append(record)
                pending += children(of: record)
            }
            return found
        }

        /// One busy member makes the group busy; it is quiet only when every member is.
        func load(_ group: [ProcessRecord]) -> Load {
            var result = group.isEmpty ? Load.unobserved : .quiet
            for record in group {
                switch TaskDetectors.load(environment.activity(record.identity), at: now) {
                case .busy: return .busy
                case .unobserved: result = .unobserved
                case .quiet: break
                }
            }
            return result
        }

        /// Whether any of them asks the Mac to stay awake. nil when that was not read for all.
        func keepsAwake(_ group: [ProcessRecord]) -> Bool? {
            var complete = true
            for record in group {
                guard let signals = environment.signals(record.identity), let held = signals.assertions,
                      TaskDetectors.seconds(from: signals.measuredAt, to: now) <= TaskDetectors.staleAfter else {
                    complete = false
                    continue
                }
                if !held.isDisjoint(with: TaskDetectors.wakeKinds) { return true }
            }
            return complete ? false : nil
        }
    }

    private typealias Report = (Detector, ProcessRecord?, [ProcessRecord], Verdict, OpenResources?) -> Void

    // MARK: Detectors

    private func claude(_ pass: Pass, _ report: Report) {
        let sessions = pass.records.filter { pass.family($0) == .claudeCode }
        if sessions.isEmpty { return }
        sources.refresh()
        for session in sessions {
            let tree = pass.tree([session])
            let load = pass.load(tree)
            let state = autoreleasepool { sources.claudeState(session.identity) }
            // A shell or build tool still open is a command in progress; a shell that only starts an
            // MCP server is not one.
            let commands = pass.tree(pass.children(of: session), skipping: { pass.family($0) == .mcpServer })
            let commandOpen = commands.contains { record in
                [.shell, .buildTool].contains(pass.family(record))
                    && !pass.tree([record]).contains { pass.family($0) == .mcpServer }
            }
            let verdict: Verdict
            if state?.status == .busy {
                verdict = .seemsWorking("Claude Code’un oturum kaydı süren bir görev bildiriyor.")
            } else if commandOpen {
                verdict = .working("Oturumun başlattığı bir komut hâlâ açık.")
            } else if load == .busy {
                verdict = .seemsWorking("Oturumda veya başlattığı süreçlerde işlem etkinliği var.")
            } else if let state {
                if load == .quiet {
                    let minutes = state.since.map { environment.date().timeIntervalSince($0) / 60 }
                    let span = minutes.flatMap { $0 >= 1 && $0 < 1e7 ? "\(Int($0)) dakikadır " : nil } ?? ""
                    verdict = .waiting("Oturum kaydı \(span)yeni istek beklediğini bildiriyor; bağlı süreçler de sessiz.")
                } else {
                    verdict = .unknown("Oturum beklemede görünüyor ama bağlı süreçler henüz yeterince gözlenmedi.")
                }
            } else {
                verdict = .unknown("Oturum durumu okunamadı. Claude Code yanıt beklerken de sessiz görünür.")
            }
            report(.claudeCode, session, tree, verdict, nil)
        }
    }

    /// Never waiting: its conversation records are not read, and it is quiet while a model answers.
    private func codex(_ pass: Pass, _ report: Report) {
        let members = pass.tree(pass.records.filter { pass.family($0) == .codex })
        if members.isEmpty { return }
        report(.codex, nil, members, pass.load(members) == .busy
            ? .seemsWorking("Codex süreçlerinde işlem etkinliği var.")
            : .unknown("Codex konuşma kayıtları okunmadığı için görevinin bitip bitmediği bilinmiyor."), nil)
    }

    private func matlab(_ pass: Pass, _ report: Report) {
        let all = pass.records.filter { pass.family($0) == .matlab }
        let workersBusy = pass.load(pass.tree(all.filter { pass.info($0)?.kind == .matlabWorker })) == .busy
        for record in all {
            let tree = pass.tree([record])
            let load = pass.load(tree)
            let verdict: Verdict
            switch pass.info(record)?.kind {
            case .matlabBatch:
                verdict = .working("MATLAB bir toplu iş yürütüyor; iş bitince kendisi kapanır.")
            case .matlabWorker:
                verdict = load == .busy
                    ? .seemsWorking("Paralel hesap yardımcısında işlem etkinliği var.")
                    : .unknown("Paralel hesap havuzu açık; sırada iş olup olmadığı görülemez.")
            case let kind:
                if load == .busy || workersBusy {
                    verdict = .seemsWorking("MATLAB’da veya hesap yardımcılarında işlem etkinliği var.")
                } else if load == .unobserved {
                    verdict = .unknown("MATLAB henüz yeterince gözlenmedi.")
                } else if kind == .matlabEngine {
                    verdict = .waiting("MATLAB sessiz; bağlı programdan komut bekliyor gibi görünüyor.")
                } else {
                    verdict = .waiting("MATLAB sessiz. Değişkenler ve kaydedilmemiş dosyalar görülemez.")
                }
            }
            report(.matlab, record, tree, verdict, nil)
        }
    }

    /// That a machine or container exists is not work going on in it: only activity says working, and
    /// while one exists nothing says waiting.
    private func holding(_ resources: OpenResources?, _ load: Load, thing: String, product: String,
                         none: String) -> Verdict {
        if load == .busy { return .seemsWorking("\(product) süreçlerinde işlem etkinliği var.") }
        guard let resources else { return .unknown("Açık \(thing) olup olmadığı okunamadı.") }
        if resources.running > 0 {
            return .unknown("\(resources.running) \(thing) çalışıyor; içinde iş olup olmadığı görülemez.")
        }
        guard let paused = resources.paused else {
            return .unknown("Çalışan \(thing) yok; duraklatılmış olan var mı bilinmiyor.")
        }
        if paused > 0 { return .unknown("\(paused) \(thing) duraklatılmış olarak bekliyor.") }
        return load == .quiet ? .waiting(none)
            : .unknown("Açık \(thing) yok; diğer \(product) işleri henüz gözlenmedi.")
    }

    private func parallels(_ pass: Pass, _ report: Report) {
        let members = pass.records.filter { $0.path?.contains("/Parallels Desktop.app/") == true }
        // Background services alone are not the product in use, and are not worth a query.
        guard members.contains(where: { ["prl_client_app", "prl_vm_app"].contains($0.executableName) }) else {
            environment.machineQuery.forget()
            return
        }
        let resources = environment.machineQuery.latest(at: pass.now, ask: environment.machines)
        report(.parallels, nil, members,
               holding(resources, pass.load(members), thing: "sanal makine", product: "Parallels",
                       none: "Açık sanal makine yok ve Parallels sessiz."), resources)
    }

    private func docker(_ pass: Pass, _ report: Report) {
        let members = pass.records.filter { pass.family($0) == .container }
        if members.isEmpty {
            environment.containerQuery.forget()
            return
        }
        let resources = environment.containerQuery.latest(at: pass.now, ask: environment.containers)
        // Image builds run in the virtual machine, which macOS starts as a process of its own. One
        // whose owner cannot be told is counted too.
        let owners = Set(members.map(\.identity.pid))
        let machines = pass.records.filter { record in
            record.path?.contains("com.apple.Virtualization.VirtualMachine") == true
                && environment.responsible(record.identity.pid).map(owners.contains) != false
        }
        report(.docker, nil, members + machines,
               holding(resources, pass.load(members + machines), thing: "konteyner", product: "Docker",
                       none: "Açık konteyner yok ve Docker sessiz. İmaj derlemesi olup olmadığı görülemez."),
               resources)
    }

    private func xcode(_ pass: Pass, _ report: Report) {
        /// These stay up as long as Xcode does, building or not.
        let buildServices: Set = ["swbbuildservice", "xcbbuildservice"]
        func isBuildService(_ record: ProcessRecord) -> Bool {
            buildServices.contains(record.executableName.lowercased())
        }
        var apps: [ProcessRecord] = [], builds: [ProcessRecord] = [], debuggers: [ProcessRecord] = []
        var services: [ProcessRecord] = [], simulators: [ProcessRecord] = []
        for record in pass.records {
            let name = record.executableName
            if name == "Xcode", record.path?.hasSuffix(".app/Contents/MacOS/Xcode") == true { apps.append(record) }
            else if name == "launchd_sim" { simulators.append(record) }
            else if isBuildService(record) { services.append(record) }
            else if name == "xctest" { builds.append(record) }
            else if pass.family(record) == .buildTool {
                if pass.info(record)?.kind == .debugger { debuggers.append(record) } else { builds.append(record) }
            }
        }
        // A build service with something under it is running a build step.
        builds += services.filter { !pass.children(of: $0).isEmpty }
        if apps.isEmpty && builds.isEmpty && debuggers.isEmpty && simulators.isEmpty { return }
        let members = pass.tree(apps + builds + debuggers + services + simulators,
                                skipping: { pass.family($0) == .mcpServer })
        let load = pass.load(members)
        let verdict: Verdict
        if !debuggers.isEmpty {
            verdict = .working("Bir hata ayıklama oturumu açık.")
        } else if !builds.isEmpty {
            verdict = .working("Derleme veya test sürüyor.")
        } else if load == .busy {
            verdict = .seemsWorking("Xcode veya araçlarında işlem etkinliği var.")
        } else if !simulators.isEmpty {
            verdict = .unknown("Simülatör açık; içinde süren iş görülemez.")
        } else if load == .quiet {
            verdict = .waiting("Derleme veya hata ayıklama görülmüyor. Kaydedilmemiş dosyalar görülemez.")
        } else {
            verdict = .unknown("Xcode henüz yeterince gözlenmedi.")
        }
        report(.xcode, nil, members, verdict, nil)
    }

    private func chrome(_ pass: Pass, _ report: Report) {
        let members = pass.records.filter { record in
            record.path.map { $0.contains("/Google Chrome.app/") || $0.contains("/Google Chrome Canary.app/") } == true
        }
        // Without the browser itself, what is left is its updater or crash reporter.
        guard members.contains(where: { record in
            record.path?.hasSuffix(".app/Contents/MacOS/" + record.executableName) == true
                && record.executableName.hasPrefix("Google Chrome") && !IdentityRules.nestedBundle(record.path ?? "")
        }) else { return }
        let load = pass.load(members)
        let awake = pass.keepsAwake(members)
        let pages = members.filter { pass.info($0)?.kind == .windowDrawing }.count
        let verdict: Verdict
        if awake == true {
            verdict = .working("Chrome Mac’in uykuya geçmesini engelliyor; ses, video veya görüşme sürüyor olabilir.")
        } else if load == .busy {
            verdict = .seemsWorking("Chrome sekmelerinde veya uzantılarında işlem etkinliği var.")
        } else if load == .quiet && awake == false {
            verdict = .waiting("Chrome sessiz (\(pages) sayfa süreci). Sekmelerin içeriği görülemez.")
        } else {
            verdict = .unknown("Chrome henüz yeterince gözlenmedi.")
        }
        report(.chrome, nil, members, verdict, nil)
    }

    /// Python and Node processes, MCP servers run by them included. Only a server or a notebook is
    /// ever called waiting: a quiet script may simply be between two steps of its work.
    private func runtimes(_ pass: Pass, _ report: Report) {
        for record in pass.records {
            guard let info = pass.info(record), info.family == .python || info.family == .node
                    || info.family == .mcpServer && IdentityRules.isRuntime(record.executableName) else { continue }
            let tree = pass.tree([record])
            let load = pass.load(tree)
            let verdict: Verdict
            if load == .busy {
                verdict = .seemsWorking("Süreçte veya başlattıklarında işlem etkinliği var.")
            } else if info.kind == .packageInstall {
                verdict = .working("Paket kurulumu sürüyor.")
            } else if ![.devServer, .webServer, .notebook, .mcpServer].contains(info.kind) {
                verdict = .unknown("Bu işin bitip bitmediği sessizliğinden anlaşılamaz.")
            } else if load == .unobserved {
                verdict = .unknown("Süreç henüz yeterince gözlenmedi.")
            } else if info.kind == .notebook {
                verdict = .waiting("Not defteri sessiz; değişkenleri bellekte duruyor.")
            } else if let port = info.ports.first {
                verdict = .waiting("Port \(port) üzerinde istek bekliyor gibi görünüyor.")
            } else {
                verdict = .waiting("Sunucu sessiz; istek bekliyor gibi görünüyor.")
            }
            report(.runtime, record, tree, verdict, nil)
        }
    }
}
