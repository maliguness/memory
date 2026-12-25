import Foundation

enum RecommendationKind {
    case candidate, caution, protected

    var title: String {
        switch self {
        case .candidate: "Kapatma adayı"
        case .caution: "Dikkat"
        case .protected: "Korunuyor"
        }
    }
}

struct Recommendation {
    let kind: RecommendationKind
    let reason: String
    var active = false
}

enum DockerStatus {
    case running(Int), unknown

    static func checkLocal() -> Self {
        let desktop = "/Applications/Docker.app/Contents/Resources/bin/docker"
        guard FileManager.default.isExecutableFile(atPath: desktop) else { return .unknown }
        let socket = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".docker/run/docker.sock").path
        var info = stat()
        guard lstat(socket, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK,
              info.st_uid == getuid() else { return .unknown }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: desktop)
        process.arguments = ["--host", "unix://" + socket, "info", "--format", "{{.ContainersRunning}}"]
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "PATH": "/usr/bin:/bin", "DOCKER_CONFIG": "/var/empty"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .unknown }

        let deadline = ContinuousClock.now + .seconds(1)
        while process.isRunning, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        if process.isRunning {
            process.terminate() // This is only the CLI subprocess started above.
            return .unknown
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let data = try? output.fileHandleForReading.read(upToCount: 64),
              let count = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              count >= 0 else { return .unknown }
        return .running(count)
    }
}

enum Policy {
    private static let passiveUtilities = [
        "com.apple.calculator": "/System/Applications/Calculator.app",
        "com.apple.dictionary": "/System/Applications/Dictionary.app",
        "com.apple.DigitalColorMeter": "/System/Applications/Utilities/Digital Color Meter.app"
    ]

    static func isPassiveUtility(_ app: AppIdentity) -> Bool {
        passiveUtilities[app.bundleID] == app.bundlePath
    }

    static func isChatGPT(_ bundleID: String, name: String, path: String) -> Bool {
        let id = bundleID.lowercased()
        return id == "com.openai.chat" || id.hasPrefix("com.openai.chat.")
            || name.lowercased() == "chatgpt" || path.lowercased().contains("/chatgpt.app")
    }

    static func containsCodex(_ label: String) -> Bool {
        label.lowercased().contains("codex")
    }

    static func protection(for app: AppIdentity, name: String,
                           flaggedSystem: Bool, prohibited: Bool, userProtected: Bool,
                           codexHost: Bool) -> String? {
        if app.process.pid == getpid() { return "Memory kendi sürecini koruyor." }
        if containsCodex(app.bundleID + " " + name) || codexHost {
            return "Aktif Codex geliştirme zinciri korunuyor."
        }
        if isChatGPT(app.bundleID, name: name, path: app.bundlePath) {
            return "ChatGPT oturumu korunuyor."
        }
        if flaggedSystem || (app.bundlePath.hasPrefix("/System/") && !isPassiveUtility(app))
            || app.bundlePath.hasPrefix("/usr/") || app.bundlePath.hasPrefix("/Library/Apple/")
                       || app.process.uid != getuid() {
            return "Sistem bileşeni korunuyor."
        }
        if prohibited { return "Ana uygulama kimliği hazır değil." }
        if userProtected { return "Korumalı uygulamalar listesinde." }
        return nil
    }

    static func isCodex(_ record: ProcessRecord) -> Bool {
        let executable = record.executableName.lowercased()
        let path = record.path?.lowercased() ?? ""
        return executable == "codex" || executable.hasPrefix("codex (") || executable.hasPrefix("codex-")
            || path.contains("/codex.app/") || path.contains("/codex (aperitif).app/")
    }

    static func isParallels(_ bundleID: String) -> Bool {
        bundleID.lowercased() == "com.parallels.desktop.console"
    }

    static func isDocker(_ bundleID: String) -> Bool {
        bundleID.lowercased().hasPrefix("com.docker.")
    }

    static func recommend(app: AppIdentity, name: String, protection: String?, processes: [ProcessRecord],
                          previous: [ProcessIdentity: ProcessCounters], seconds: Double,
                          docker: DockerStatus, parallels: ParallelsStatus = .unknown, frontmost: Bool = false,
                          relatedTasks: Bool = false) -> Recommendation {
        if let protection { return Recommendation(kind: .protected, reason: protection) }
        let label = (app.bundleID + " " + name).lowercased()
        if isDocker(app.bundleID) {
            switch docker {
            case .running(let count) where count > 0:
                return Recommendation(kind: .caution, reason: "Yerel Docker’da \(count) çalışan konteyner var.", active: true)
            case .running:
                return Recommendation(kind: .caution, reason: "Yerel Docker’da çalışan konteyner yok. Derleme ve diğer görevler bilinmiyor.")
            case .unknown:
                return Recommendation(kind: .caution, reason: "Yerel Docker konteyner durumu doğrulanamadı.")
            }
        }
        if isParallels(app.bundleID) {
            switch parallels {
            case .running(let count):
                return Recommendation(kind: .caution, reason: "\(count) etkin sanal makine var. Kapatma VM’yi etkileyebilir.", active: true)
            case .knownNoRunning:
                return Recommendation(kind: .caution, reason: "Çalışan VM görülmedi. Diğer Parallels görevleri belirsiz.")
            case .unknown:
                return Recommendation(kind: .caution, reason: "Sanal makine durumu doğrulanamadı.")
            }
        }
        if frontmost {
            return Recommendation(kind: .caution, reason: "Uygulama şu anda ön planda.", active: true)
        }
        if ["claude", "matlab", "ltspice", "xcode"].contains(where: { label.contains($0) }) {
            let active = processes.contains { observedActivity($0, previous: previous[$0.identity], seconds: seconds) == .active }
            return Recommendation(kind: .caution, reason: active
                ? "Uygulama veya bağlı görevde etkinlik gözlendi."
                : "Bağlı görevler ve diğer oturumlar doğrulanamadı.", active: active)
        }
        let assessment = processes.map { observedActivity($0, previous: previous[$0.identity], seconds: seconds) }
        if assessment.contains(.active) {
            return Recommendation(kind: .caution, reason: "İşlemci veya disk etkinliği gözlendi.", active: true)
        }
        if processes.isEmpty || assessment.contains(.unknown) {
            return Recommendation(kind: .caution, reason: "Etkinlik gözlemi henüz tamamlanmadı.")
        }
        if processes.count == 1, !relatedTasks, isPassiveUtility(app) {
            return Recommendation(kind: .candidate, reason: "Bu yardımcı araçta etkin işlem ve bağlı süreç görülmedi.")
        }
        if processes.count > 1 {
            return Recommendation(kind: .caution, reason: "Bağlı süreçler sessiz. Görev durumu doğrulanamadı.")
        }
        return Recommendation(kind: .caution, reason: "Ölçülen etkinlik düşük. Görev veya belge durumu bilinmiyor.")
    }

    enum Activity { case active, quiet, unknown }

    static func cpuPercent(_ record: ProcessRecord, previous: ProcessCounters?, seconds: Double) -> Double? {
        guard seconds > 0, let now = record.counters, let previous, now.cpu >= previous.cpu else { return nil }
        return Double(now.cpu - previous.cpu) / (seconds * 10_000_000)
    }

    static func observedActivity(_ record: ProcessRecord, previous: ProcessCounters?, seconds: Double) -> Activity {
        guard let cpu = cpuPercent(record, previous: previous, seconds: seconds),
              let now = record.counters, let previous,
              now.diskRead >= previous.diskRead, now.diskWrite >= previous.diskWrite else { return .unknown }
        return cpu > 2 || now.diskRead > previous.diskRead || now.diskWrite > previous.diskWrite ? .active : .quiet
    }

    static func processRecommendation(_ record: ProcessRecord, context: ProcessContext, protection: String?,
                                      knownIdle: Bool, activity: Activity, activeChild: Bool) -> Recommendation {
        if let protection { return Recommendation(kind: .protected, reason: protection) }
        if context.session == "MATLAB toplu iş" {
            return Recommendation(kind: .caution, reason: "MATLAB toplu iş oturumu açık. Hesaplama kesilebilir.", active: true)
        }
        if record.executableName == "prl_vm_app" && record.path?.contains("/Parallels Desktop.app/") == true {
            return Recommendation(kind: .caution, reason: "Sanal makine süreci açık. Zorunlu kapatma VM’yi etkileyebilir.", active: true)
        }
        if activity == .active || activeChild {
            let reason = context.role == .matlab || context.role == .matlabEngine
                ? "MATLAB’da işlemci veya disk etkinliği var. Hesaplama kesilebilir."
                : "Süreçte veya alt görevde etkinlik var. Görev kesilebilir."
            return Recommendation(kind: .caution, reason: reason, active: true)
        }
        if knownIdle && activity == .quiet {
            return Recommendation(kind: .candidate, reason: "Bağımsız bekleme süreci. Bağlı iş veya etkinlik görülmedi.")
        }
        return Recommendation(kind: .caution, reason: "Görev ve bağımlılık durumu doğrulanamadı.")
    }
}

enum ParallelsStatus {
    case running(Int), knownNoRunning, unknown

    /// The status for the panel and the counts for the detectors, from one query.
    static func read() -> (status: Self, resources: OpenResources?) {
        let failed: (Self, OpenResources?) = (.unknown, nil)
        let path = "/Applications/Parallels Desktop.app/Contents/MacOS/prlctl"
        guard FileManager.default.isExecutableFile(atPath: path) else { return failed }
        let query = Process()
        query.executableURL = URL(fileURLWithPath: path)
        query.arguments = ["list", "-a", "-o", "status", "--no-header"]
        query.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        query.standardOutput = output
        query.standardError = FileHandle.nullDevice
        query.standardInput = FileHandle.nullDevice
        do { try query.run() } catch { return failed }
        let deadline = ContinuousClock.now + .seconds(1)
        while query.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.025) }
        if query.isRunning {
            query.terminate() // The read-only prlctl query, never a VM or service.
            return failed
        }
        guard query.terminationStatus == 0,
              let data = try? output.fileHandleForReading.read(upToCount: 4096), data.count < 4096 else { return failed }
        let text = String(decoding: data, as: UTF8.self)
        return (parse(text), resources(text))
    }

    static func resources(_ output: String) -> OpenResources? {
        switch parse(output) {
        case .unknown: return nil
        case .knownNoRunning: return OpenResources(running: 0, paused: 0)
        case .running(let active):
            let paused = output.lowercased().split(whereSeparator: \.isWhitespace).filter { $0 == "paused" }.count
            return OpenResources(running: active - paused, paused: paused)
        }
    }

    static func parse(_ output: String) -> Self {
        let states = output.lowercased().split(whereSeparator: \.isWhitespace)
        // Nothing listed cannot be told apart from a query that said nothing.
        guard !states.isEmpty else { return .unknown }
        let running = states.filter { ["running", "paused", "starting", "resuming", "suspending", "stopping"].contains($0) }.count
        if running > 0 { return .running(running) }
        return states.allSatisfy { ["stopped", "suspended"].contains($0) } ? .knownNoRunning : .unknown
    }
}

/// Remembers, for as long as each process lives, that it was started inside a Codex chain.
/// The kernel reparents a child to launchd when its parent exits, which erases the live
/// lineage. Entries only ever add protection.
final class ProtectionLedger: @unchecked Sendable {
    static let shared = ProtectionLedger()

    private let lock = NSLock()
    private var remembered: Set<ProcessIdentity> = []
    /// Policy.isCodex reads nothing but the path, or the name without one, so its answer is kept
    /// per value of that. A process that execs something else has another key.
    private var codexAnswers: [String: Bool] = [:]
    private let responsible: (pid_t) -> pid_t?

    init(responsible: @escaping (pid_t) -> pid_t? = ProtectionLedger.systemResponsible) {
        self.responsible = responsible
    }

    /// Undocumented and optional: when the symbol is missing this signal is simply absent.
    static let systemResponsible: (pid_t) -> pid_t? = {
        typealias Function = @convention(c) (pid_t) -> pid_t
        guard let image = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(image, "responsibility_get_pid_responsible_for_pid") else { return { _ in nil } }
        let function = unsafeBitCast(symbol, to: Function.self)
        return { pid in
            let owner = function(pid)
            return owner > 1 && owner != pid ? owner : nil
        }
    }()

    /// Returns the identities in `records` that belong to a Codex chain, now or earlier.
    @discardableResult
    func observe(_ records: [pid_t: ProcessRecord]) -> Set<ProcessIdentity> {
        lock.lock()
        defer { lock.unlock() }
        // A process missing from this snapshot is forgotten only once it has really exited.
        let present = Set(records.values.map(\.identity))
        remembered = remembered.filter { present.contains($0) || !ProcessRecord.hasExited($0) }
        if codexAnswers.count > 4_096 { codexAnswers = [:] }
        func isCodex(_ record: ProcessRecord) -> Bool {
            let key = record.path ?? "\0" + record.name
            if let answer = codexAnswers[key] { return answer }
            let answer = Policy.isCodex(record)
            codexAnswers[key] = answer
            return answer
        }
        // This also runs with the panel closed: classify each process once and walk each parent once.
        var known: [pid_t: Bool] = [:]
        known.reserveCapacity(records.count)
        func inherits(_ record: ProcessRecord) -> Bool {
            if let answer = known[record.identity.pid] { return answer }
            known[record.identity.pid] = false // Terminates a malformed, cyclic snapshot.
            var answer = remembered.contains(record.identity) || isCodex(record)
            if !answer, let parent = record.parent(in: records) { answer = inherits(parent) }
            known[record.identity.pid] = answer
            return answer
        }
        // Repeated, because one orphan may name another that is adopted later in the same pass.
        var adopting = true
        while adopting {
            adopting = false
            for record in records.values where record.parent == 1 && !inherits(record) {
                if let pid = responsible(record.identity.pid), let owner = records[pid],
                   owner.identity.startedBeforeOrAt(record.identity), inherits(owner) {
                    remembered.insert(record.identity)
                    known.removeAll(keepingCapacity: true)
                    adopting = true
                }
            }
        }
        for record in records.values where inherits(record) {
            remembered.insert(record.identity)
        }
        return remembered.intersection(present)
    }
}

/// The one place that keeps Memory from signalling a Claude Desktop session's own process, or the
/// launch wrapper above it, by any route. What the session started and terminal sessions are judged
/// as before.
enum DesktopSessionGuard {
    static let reason = "Claude Desktop’ın süreci olabilir; Memory doğrudan sinyal göndermez. "
        + "Claude’da arşivleyin ya da Etkinlik Monitörü’nü kullanın."

    /// Quitting the whole Claude application has never been tried end to end, so the beta keeps it shut.
    static let allowsApplicationQuit = false
    static let applicationQuitClosed = "Claude uygulamasını kapatma bu sürümde kapalı: henüz uçtan uca "
        + "denenmedi. Claude’un kendi menüsünden çıkabilirsiniz."

    static func isApplication(_ app: AppIdentity) -> Bool {
        app.bundleID == "com.anthropic.claudefordesktop" || app.bundlePath.hasSuffix("/Claude.app")
    }

    /// The app route's rule. The Claude application, where quitting it is allowed at all, may only be
    /// asked to quit, and only after an explicit confirmation; anything else the guard holds is not to
    /// be quit by this route either.
    static func appRefusal(_ app: AppIdentity, held: Bool, force: Bool, riskConfirmed: Bool,
                           allowed: Bool = allowsApplicationQuit) -> String? {
        guard isApplication(app) else { return held ? reason : nil }
        guard allowed else { return applicationQuitClosed }
        if force { return "Claude uygulaması zorla kapatılmaz." }
        return riskConfirmed ? nil : "Claude uygulaması yalnız açık onayla kapatılır."
    }

    private static let lock = NSLock()
    private static let sources = IdentitySources(home: FileManager.default.homeDirectoryForCurrentUser.path)
    private static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "tcsh", "ksh"]

    /// The validated session record of a process.
    static func recorded(_ identity: ProcessIdentity) -> ClaudeSession? {
        lock.lock()
        defer { lock.unlock() }
        return autoreleasepool { sources.claudeSession(identity) }
    }

    /// Fails closed: what could be a Desktop session's process, or what starts one, is held unless
    /// it is shown to be a terminal's. A missing record or a gap in the inventory shows nothing.
    static func holds(_ record: ProcessRecord, in records: [pid_t: ProcessRecord],
                      session: (ProcessIdentity) -> ClaudeSession?) -> Bool {
        // The application's own processes, whatever they are called: none is signalled directly.
        if record.path?.contains("/Claude.app/Contents/") == true { return true }
        // Any wrapper, by its name alone: nothing above or below it has to be in the inventory.
        if record.executableName == "disclaimer" { return true }
        let binary = isClaudeCode(record)
        guard binary || ["node", "bun"].contains(record.executableName) else { return false }
        let above = record.lineage(in: records)
        // The app's own executable, or one of its at any depth above: nothing excuses that.
        if binary, showsApplication(record) || above.contains(where: showsApplication) { return true }
        // A record only ever adds protection: what one says cannot free a process.
        if session(record.identity)?.fromDesktopApp == true { return true }
        // Below another Claude Code it is something a session started. node and bun are
        // held by their record only: the app runs its sessions from its own binary.
        guard binary, !above.contains(where: isClaudeCode) else { return false }
        return !isInTerminal(record, above: above)
    }

    private static func isClaudeCode(_ record: ProcessRecord) -> Bool {
        record.executableName == "claude" || record.path?.contains("/.local/share/claude/versions/") == true
    }

    /// The application, or the Claude Code it keeps (whose own bundle is "claude.app").
    private static func showsApplication(_ record: ProcessRecord) -> Bool {
        record.path?.contains("/Claude.app/Contents/") == true
            || isClaudeCode(record) && record.path?.contains("/Library/Application Support/Claude/") == true
    }

    /// The foreground job of a terminal whose shell handed it over, as an interactive shell
    /// does by giving a job its own group. The app gives its sessions no terminal.
    private static func isInTerminal(_ record: ProcessRecord, above: [ProcessRecord]) -> Bool {
        guard case .attached(let device, .some(true))? = record.terminal else { return false }
        return above.contains {
            shells.contains($0.executableName) && $0.terminal == .attached(device: device, foreground: false)
        }
    }
}

struct ProcessProtections {
    let codexChain: Set<pid_t>
    private let directCodex: Set<pid_t>
    private let inherited: Set<ProcessIdentity>
    private let fixed: Set<pid_t>
    private let protectedBundles: [String]
    private let records: [pid_t: ProcessRecord]
    private let sessions: (ProcessIdentity) -> ClaudeSession?

    init(records: [pid_t: ProcessRecord], apps: [WorkspaceApp], userProtected: Set<String>,
         ledger: ProtectionLedger = .shared,
         sessions: @escaping (ProcessIdentity) -> ClaudeSession? = DesktopSessionGuard.recorded) {
        self.records = records
        self.sessions = sessions
        inherited = ledger.observe(records)
        let seeds = records.values.filter(Policy.isCodex)
        directCodex = Set(seeds.map(\.identity.pid))
        codexChain = directCodex.union(seeds.flatMap { $0.lineage(in: records).map(\.identity.pid) })
        let protected = apps.filter { userProtected.contains($0.bundleID)
            || Policy.isChatGPT($0.bundleID, name: $0.name, path: $0.bundlePath) }
        fixed = Set(protected.map(\.key.pid)).union([getpid()])
        protectedBundles = protected.map { $0.bundlePath + "/" }
    }

    /// Codex itself, a host of it, or anything remembered as started by it.
    func isCodexBound(_ pid: pid_t) -> Bool {
        codexChain.contains(pid) || records[pid].map { inherited.contains($0.identity) } == true
    }

    func reason(for record: ProcessRecord) -> String? {
        let pid = record.identity.pid
        if pid == getpid() { return "Memory’nin kendi süreci." }
        if record.identity.uid != getuid() || getuid() == 0 { return "Süreç mevcut kullanıcıya ait değil." }
        guard let path = record.path else { return "Yürütülebilir dosya doğrulanamadı." }
        let critical = ["launchd", "kernel_task", "windowserver", "loginwindow", "securityd", "coreauthd"]
        if record.flags & UInt32(PROC_FLAG_SYSTEM) != 0 || critical.contains(record.executableName.lowercased())
            || ["/System/", "/usr/libexec/", "/Library/Apple/"].contains(where: path.hasPrefix) {
            return "Kritik veya macOS’a ait sistem bileşeni."
        }
        let chain = record.lineage(in: records).map(\.identity.pid)
        if codexChain.contains(pid) || chain.contains(where: directCodex.contains)
            || inherited.contains(record.identity) {
            return "Aktif Codex geliştirme zinciri korunuyor."
        }
        if fixed.contains(pid) || chain.contains(where: fixed.contains)
            || protectedBundles.contains(where: path.hasPrefix) || Policy.isChatGPT("", name: record.name, path: path) {
            return "Korumalı uygulama veya oturum."
        }
        if DesktopSessionGuard.holds(record, in: records, session: sessions) { return DesktopSessionGuard.reason }
        return nil
    }
}
