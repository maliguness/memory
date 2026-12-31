import Darwin
import Foundation

// Maps one sample and the engines' answers onto the panel's values. Every process is in exactly one
// group: a Claude session's in "Claude Code", an app's in its app, what a session left behind in a card
// of its own, the rest in a task card or in the background list. A quit target is only ever the one the
// sample already made.

struct PanelInput {
    let sample: ApplicationSample
    let sessions: SessionSnapshot
    var ranked: [(target: ScoringTarget, assessment: Assessment)] = []
    var reports: [DetectorReport] = []
    var preferences = ScoringPreferences()
    var info: (ProcessIdentity) -> ProcessIdentityInfo? = { IdentityEngine.shared.info(for: $0) }
    var activity: (ProcessIdentity) -> ProcessActivity? = { ActivityLedger.shared.activity(for: $0) }
    var name: (NameKey) -> String? = { _ in nil }
    var commandKey: (ProcessRecord) -> NameKey? = { NameKeyCache.shared.key(for: $0) }
    var now = SuspendingClock.now
}

/// Reading a command line takes a call per process, so the digest is kept while the process lives.
final class NameKeyCache: @unchecked Sendable {
    static let shared = NameKeyCache()
    private let lock = NSLock()
    private var keys: [ProcessIdentity: (path: String?, key: NameKey?)] = [:]

    func key(for record: ProcessRecord) -> NameKey? {
        lock.lock()
        defer { lock.unlock() }
        if let known = keys[record.identity], known.path == record.path { return known.key }
        if keys.count > 2_000 { keys = [:] }
        let key = NameKey.command(record)
        keys[record.identity] = (record.path, key)
        return key
    }
}

enum PanelBuilder {
    /// Below this a candidate is folded away. Presentation only.
    static let smallBytes: UInt64 = 100 * 1_048_576
    /// How many review candidates are listed before "Tümünü göster", in the engine's order.
    static let reviewLimit = 5

    static let claudeGroupID = "claude-code"
    static let leftoverGroupID = "claude-leftover"
    static let backgroundGroupID = "background"

    private static let taskFamilies: Set<ProcessFamily> =
        [.node, .python, .java, .matlab, .mcpServer, .codex, .claudeCode, .buildTool, .virtualMachine, .container]

    static func build(_ input: PanelInput) -> PanelData {
        let context = Context(input)
        var groups: [PanelGroup] = []
        var members: Set<ProcessIdentity> = []
        if let claude = context.claudeGroup() {
            members = Set(claude.allProcesses.map(\.id))
            groups.append(claude)
        }
        if let leftover = context.leftoverGroup(taken: members, sessions: groups.flatMap(\.allProcesses)) {
            members.formUnion(leftover.allProcesses.map(\.id))
            groups.append(leftover)
        }
        groups += input.sample.rows.compactMap { context.appGroup($0, without: members) }
        groups += context.taskGroups(input.sample.background.filter { !members.contains($0.id) })
        addPortHints(&groups, info: input.info)
        return PanelData(groups: groups, suggestions: suggestions(input, groups: groups),
                         preferences: input.preferences)
    }

    /// Two with the same name and project are told apart by their port.
    private static func addPortHints(_ groups: inout [PanelGroup], info: (ProcessIdentity) -> ProcessIdentityInfo?) {
        func key(_ process: PanelProcess) -> String { process.name + "\0" + (process.identity.project ?? "") }
        var counts: [String: Int] = [:]
        for process in groups.flatMap(\.allProcesses) { counts[key(process), default: 0] += 1 }
        func hint(_ process: PanelProcess) -> PanelProcess {
            var process = process
            if counts[key(process), default: 0] > 1, let port = info(process.id)?.ports.first {
                process.identity.portHint = Int(port)
            }
            process.children = process.children.map(hint)
            return process
        }
        for index in groups.indices { groups[index].processes = groups[index].processes.map(hint) }
    }

    /// The engine's order, one suggestion per thing: what one would close is not listed again.
    static func suggestions(_ input: PanelInput, groups: [PanelGroup]) -> [PanelSuggestion] {
        var rows: [ProcessIdentity: (PanelGroup, PanelProcess)] = [:]
        for group in groups {
            for process in group.allProcesses { rows[process.id] = (group, process) }
        }
        var covered: Set<ProcessIdentity> = []
        var result: [PanelSuggestion] = []
        for (target, assessment) in input.ranked where assessment.tier != .excluded {
            guard let root = target.members.first?.identity, !covered.contains(root), let (group, process) = rows[root]
            else { continue }
            let asApp = target.app != nil && group.quit?.identity == root
            guard asApp || target.app == nil && process.quit != nil else { continue }
            // What a session left behind is never a safe candidate, and none at all while it is still open.
            if case .detached? = process.identity.leftover { continue }
            let held = asApp ? group.held : process.held
            let isSmall = held.unmeasured == 0 && held.measured < smallBytes
            let suitability: Suitability = assessment.tier == .safe && process.identity.leftover == nil
                ? .safe : .review
            covered.formUnion(target.members.map(\.identity))
            result.append(PanelSuggestion(target: asApp && group.single == nil ? .group(group.id) : .process(root),
                                          suitability: suitability, reason: assessment.reason, held: held,
                                          isSmall: isSmall))
        }
        return result
    }

    private struct Context {
        let input: PanelInput
        let rows: [ProcessIdentity: ProcessRow]
        /// What the engine says about single processes, and about apps by their main process.
        let processAssessments: [ProcessIdentity: Assessment]
        let appAssessments: [ProcessIdentity: Assessment]
        let user = NSUserName()

        init(_ input: PanelInput) {
            self.input = input
            rows = Dictionary(input.sample.allProcesses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var processes: [ProcessIdentity: Assessment] = [:], apps: [ProcessIdentity: Assessment] = [:]
            for (target, assessment) in input.ranked {
                guard let root = target.members.first?.identity else { continue }
                if target.app == nil { processes[root] = assessment } else { apps[root] = assessment }
            }
            processAssessments = processes
            appAssessments = apps
        }

        func family(_ record: ProcessRecord) -> ProcessFamily? {
            input.info(record.identity)?.family
                ?? (record.executableName == "claude" ? .claudeCode : Policy.isCodex(record) ? .codex : nil)
        }

        func activity(_ record: ProcessRecord, _ observed: ProcessActivity?) -> PanelActivity? {
            let report = input.reports.first { $0.subject == record.identity }
            let state: PanelActivity? = switch report?.verdict.state {
            case .working: .running
            case .waiting: .waiting
            case .unknown: .unclear
            case nil: switch TaskDetectors.load(observed, at: input.now) {
                case .busy: .running
                case .quiet: .waiting
                case .unobserved: nil
                }
            }
            // Codex's conversation is never read, so it is never known to be waiting.
            return state == .waiting && family(record) == .codex ? .unclear : state
        }

        private func suitability(_ quit: QuitTarget?, _ assessment: Assessment?, running: Bool) -> Suitability {
            guard quit != nil else { return .protected }
            return switch assessment?.tier {
            case .safe: .safe
            case .review: .review
            case .excluded, nil: running ? .keep : .review
            }
        }

        private static func owner(_ family: ProcessFamily?) -> String? {
            switch family {
            case .node: "Bağımsız program (Node.js)"
            case .python: "Bağımsız program (Python)"
            case .java: "Bağımsız program (Java)"
            case .matlab: "MATLAB"
            case .codex: "Codex"
            case .claudeCode: "Claude Code"
            case .mcpServer: "Araç bağlantısı"
            case .systemService: "macOS"
            default: nil
            }
        }

        private static func unknownName(_ family: ProcessFamily?, _ executable: String) -> String {
            switch family {
            case .node: "Tanınmayan Node.js programı"
            case .python: "Tanınmayan Python programı"
            case .java: "Tanınmayan Java programı"
            default: executable
            }
        }

        private static func subjectLabel(_ detector: Detector) -> String {
            switch detector {
            case .claudeCode: "Claude Code oturumları"
            case .codex: "Codex"
            case .matlab: "MATLAB"
            case .docker: "Docker ve konteynerler"
            case .parallels: "Parallels"
            case .xcode: "derleme araçları"
            case .chrome: "Chrome"
            case .runtime: "Node, Python ve Java programları"
            }
        }

        private func subject(_ record: ProcessRecord, host: (id: String, name: String)?) -> PanelSubject? {
            if let host, let subject = PreferenceSubject.app(host.id) {
                return PanelSubject(subject: subject, label: "“\(host.name)”")
            }
            if let info = input.info(record.identity), let id = info.bundleID,
               let subject = PreferenceSubject.app(id) {
                return PanelSubject(subject: subject, label: "“\(info.app?.value ?? info.taskName.value)”")
            }
            guard let detector = family(record).flatMap({ Scoring.classes[$0] }) else { return nil }
            return PanelSubject(subject: .detector(detector), label: Self.subjectLabel(detector))
        }

        /// One row from the sample. `host` is the open app it belongs to.
        func process(_ row: ProcessRow, host: (id: String, name: String)? = nil,
                     isRoot: Bool = false) -> PanelProcess {
            let record = row.record
            let id = record.identity
            let info = input.info(id)
            let family = family(record)
            let unknown = info == nil || info?.kind == .unknown
            let name: String
            if let info, !unknown { name = info.taskName.value }
            else { name = Self.unknownName(family, row.displayName) }
            let identity = PanelIdentity(
                owner: info?.app?.value ?? Self.owner(family) ?? host?.name ?? "Belirlenemedi",
                project: info?.project?.value, startedBy: info?.launcher?.value.name,
                purpose: info?.purpose.value ?? "Belirlenemedi.",
                effect: unknown ? "Ne olacağı bilinmiyor. Emin değilseniz açık bırakın." : info?.kind.impact ?? "",
                confidence: unknown ? .unknown : info?.taskName.confidence ?? .unknown)
            let assessment = isRoot ? appAssessments[id] : processAssessments[id]
            let observed = input.activity(id)
            let activity = activity(record, observed)
            let suitability = suitability(row.target, assessment, running: activity == .running)
            var result = PanelProcess(
                id: id, name: name, executable: record.executableName, path: record.path ?? "Okunamadı",
                bytes: record.counters?.footprint, cpu: row.cpu, parentPID: record.parent,
                parentName: record.parent == 1 ? "launchd" : row.parentName ?? "bilinmiyor", identity: identity,
                suitability: suitability,
                reason: suitability == .protected ? row.recommendation.reason
                    : assessment?.reason ?? row.recommendation.reason,
                quit: row.target,
                detail: ProcessDetailText(pid: id.pid, name: record.executableName,
                                          user: id.uid == getuid() ? user : nil, parentPID: record.parent,
                                          parentName: record.parent == 1 ? "launchd" : row.parentName,
                                          cpuTime: record.counters?.cpu, footprint: record.counters?.footprint,
                                          started: record.startedAt))
            if result.suitability == .protected { result.identity.effect = result.reason }
            result.isPassive = row.recommendation.kind == .candidate
            result.dependency = row.dependency
            result.activeReason = row.recommendation.active ? row.recommendation.reason : nil
            result.activity = activity
            result.growth = observed?.trend.growth(current: record.counters?.footprint, at: input.now)
                .map { PanelGrowth(rise: $0.rise, seconds: $0.seconds) }
            result.isBackground = !isRoot
            result.subject = subject(record, host: host)
            result.nameKey = input.commandKey(record)
            apply(&result)
            return result
        }

        private func apply(_ process: inout PanelProcess) {
            guard let key = process.nameKey, let chosen = input.name(key) else { return }
            process.name = chosen
            process.isUserNamed = true
        }

        /// Nests rows by their parent links. What has no parent among them goes under `root` when there
        /// is one.
        private func forest(_ rows: [ProcessRow], under root: ProcessIdentity?,
                            make: (ProcessRow) -> PanelProcess) -> [PanelProcess] {
            let byPID = Dictionary(rows.map { ($0.record.identity.pid, $0.record) }, uniquingKeysWith: { a, _ in a })
            var children: [ProcessIdentity: [ProcessRow]] = [:]
            var tops: [ProcessRow] = []
            for row in rows where row.id != root {
                let parent = row.record.parent(in: byPID)?.identity
                if let parent { children[parent, default: []].append(row) }
                else if let root { children[root, default: []].append(row) }
                else { tops.append(row) }
            }
            if let root { tops = rows.filter { $0.id == root } }
            var seen: Set<ProcessIdentity> = []
            func node(_ row: ProcessRow) -> PanelProcess? {
                guard seen.insert(row.id).inserted else { return nil }
                var process = make(row)
                process.children = (children[row.id] ?? []).compactMap(node)
                return process
            }
            var result = tops.compactMap(node)
            // A cyclic snapshot loses no row.
            result += rows.compactMap { seen.contains($0.id) ? nil : node($0) }
            return result
        }

        // MARK: Claude Code

        func claudeGroup() -> PanelGroup? {
            var processes: [PanelProcess] = []
            var taken: Set<ProcessIdentity> = []
            // By project, so that the sessions of one project stand together.
            for entry in input.sessions.groups.flatMap(\.sessions) {
                let members = entry.members.compactMap { rows[$0.record.identity] }
                    .filter { taken.insert($0.id).inserted }
                guard members.contains(where: { $0.id == entry.id }) else { continue }
                processes += forest(members, under: entry.id) { row in
                    row.id == entry.id ? session(row, entry) : member(row, project: entry.project.value?.name)
                }
            }
            guard !processes.isEmpty else { return nil }
            // Claude's own icon when the app is open.
            let app = input.sample.rows.first { $0.identity.map(DesktopSessionGuard.isApplication) == true }
            var group = PanelGroup(
                id: PanelBuilder.claudeGroupID, name: "Claude Code",
                icon: app.map { .app(path: $0.app.bundlePath) } ?? .symbol("terminal", .orange),
                identity: PanelIdentity(owner: "Claude Code", purpose: "Projelerinizde yardım eden yapay zekâ aracı.",
                                        effect: "Oturumlar tek tek ele alınır.", confidence: .verified),
                quitsAsApp: false, suitability: processes.allSatisfy { $0.quit == nil } ? .protected : .review,
                reason: "Oturumlar ayrı ayrı görünür; her süreç bir kez sayılır.", keepsRows: true,
                processes: processes)
            if group.allProcesses.contains(where: \.causesProtection) {
                group.protectionNote = "Codex işi sürüyor, kapatma kapalı"
                group.reason = "Codex’in başlattığı bir iş burada sürüyor."
            }
            return group
        }

        private func member(_ row: ProcessRow, project: String?) -> PanelProcess {
            var result = process(row)
            result.identity.project = result.identity.project ?? project
            result.identity.startedBy = result.identity.startedBy ?? "Claude Code"
            result.causesProtection = Policy.isCodex(row.record)
            return result
        }

        private func session(_ row: ProcessRow, _ entry: SessionEntry) -> PanelProcess {
            var result = process(row)
            let desktop = entry.origin.value != .terminal
            let state: PanelActivity = switch entry.state.value {
            case .active: .running
            case .waiting: .waiting
            case .idle: .idle
            case .unknown: .unclear
            }
            result.name = entry.title
                ?? (entry.identification.value ? "Claude oturumu" : "Claude Code süreci (oturum doğrulanamadı)")
            result.isUserNamed = false
            result.isBackground = false
            result.activity = state
            result.identity = PanelIdentity(
                owner: entry.origin.value == .terminal ? "Claude Code (Terminal)"
                    : entry.origin.value == .desktop ? "Claude Code (Claude Desktop)" : "Claude Code",
                project: entry.project.value?.name,
                startedBy: entry.origin.value == .terminal ? "Terminal"
                    : entry.origin.value == .desktop ? "Claude uygulaması" : nil,
                purpose: "Projenizde size yardım eden bir Claude Code oturumu.",
                effect: result.quit == nil ? result.reason : TaskKind.claudeSession.impact,
                confidence: entry.identification.confidence)
            result.session = PanelSession(
                title: entry.title, isDesktop: desktop, state: state,
                stateConfidence: entry.state.confidence.sessionLabel, stateReason: entry.state.reason,
                identificationReason: entry.identification.reason, projectReason: entry.project.reason,
                total: entry.memory.value)
            result.nameKey = NameKey.session(entry)
            apply(&result)
            return result
        }

        /// What a session started and is no longer under one. What an open app holds stays on its card.
        func leftoverGroup(taken: Set<ProcessIdentity>, sessions: [PanelProcess]) -> PanelGroup? {
            let held = taken.union(input.sample.rows.flatMap(\.tree).map(\.id))
            let members = input.sessions.detached.filter { !held.contains($0.record.identity) }
            let origins = Dictionary(members.compactMap { member in member.session.map { (member.record.identity, $0) } },
                                     uniquingKeysWith: { first, _ in first })
            // Those whose starter is gone come first; the largest first among each.
            let listed = [true, false].flatMap { isOrphaned in
                members.filter { ($0.session == nil) == isOrphaned }.compactMap { rows[$0.record.identity] }
                    .sorted { $0.record.counters?.footprint ?? 0 > $1.record.counters?.footprint ?? 0 }
            }
            let processes = forest(listed, under: nil) { row in
                var result = process(row)
                let leftover: PanelLeftover = origins[row.id].map { origin in
                    .detached(session: sessions.first { $0.id == origin }?.name)
                } ?? .orphaned
                result.identity.leftover = leftover
                result.identity.startedBy = result.identity.startedBy ?? "Claude Code"
                result.dependency = leftover.dependency
                if result.suitability == .safe { result.suitability = .review }
                return result
            }
            guard !processes.isEmpty else { return nil }
            return PanelGroup(
                id: PanelBuilder.leftoverGroupID, name: PanelLeftover.groupName,
                icon: .symbol("arrow.triangle.branch", .orange),
                identity: PanelIdentity(owner: "Claude Code", purpose: PanelLeftover.purpose,
                                        effect: PanelLeftover.effect, confidence: .likely),
                quitsAsApp: false,
                suitability: processes.flatMap(\.subtree).allSatisfy { $0.quit == nil } ? .protected : .review,
                reason: PanelLeftover.reason, keepsRows: true, processes: processes)
        }

        // MARK: Apps

        func appGroup(_ row: ApplicationRow, without sessions: Set<ProcessIdentity>) -> PanelGroup? {
            let kept = row.tree.filter { !sessions.contains($0.id) }
            guard !kept.isEmpty, let identity = row.identity else { return nil }
            let root = identity.process
            let host = (id: identity.bundleID, name: row.app.name)
            var processes = forest(kept, under: kept.contains { $0.id == root } ? root : nil) {
                process($0, host: host, isRoot: $0.id == root)
            }
            // Why the app cannot be closed, when work Codex started under it is the reason.
            let isCodexApp = Policy.containsCodex(identity.bundleID + " " + row.app.name)
            let codex = row.target == nil && !isCodexApp && row.recommendation.reason.contains("Codex")
            func flag(_ process: PanelProcess) -> PanelProcess {
                var process = process
                process.causesProtection = codex && process.executable.lowercased().hasPrefix("codex")
                process.children = process.children.map(flag)
                return process
            }
            processes = processes.map(flag)

            // The engine refuses it as well; here the button gives way to the reason.
            let closed = row.target != nil && !DesktopSessionGuard.allowsApplicationQuit
                && DesktopSessionGuard.isApplication(identity)
            let target = closed ? nil : row.target
            let why = closed ? DesktopSessionGuard.applicationQuitClosed : row.recommendation.reason
            let protected = target == nil

            let assessment = appAssessments[root]
            let activity = PanelActivity.combined(processes.flatMap(\.subtree).map(\.activity))
            let suitability = suitability(target, assessment, running: row.isFrontmost || activity == .running)
            var effect = TaskKind.application.impact
            if DesktopSessionGuard.isApplication(identity) {
                effect = "Claude uygulaması ve oturumları kapanır veya etkilenir."
            }
            var group = PanelGroup(
                id: "app:\(identity.bundleID):\(root.pid)", name: row.app.name, icon: .app(path: row.app.bundlePath),
                identity: PanelIdentity(owner: row.app.name, startedBy: "Siz",
                                        purpose: TaskKind.application.purpose,
                                        effect: protected ? why : effect, confidence: .verified),
                quitsAsApp: true, suitability: suitability,
                reason: protected ? why : assessment?.reason ?? why,
                quit: target, processes: processes)
            group.isPassive = row.recommendation.kind == .candidate
            group.dependency = "Bağlı işler ve açık belgeler etkilenebilir."
            group.activeReason = row.recommendation.active ? row.recommendation.reason : nil
            group.subject = PreferenceSubject.app(identity.bundleID)
                .map { PanelSubject(subject: $0, label: "“\(row.app.name)”") }
            group.nameKey = .app(identity)
            if codex {
                group.protectionNote = "Codex işi sürüyor, kapatma kapalı"
                group.reason = "Codex’in başlattığı bir iş bu uygulamada sürüyor, bu yüzden kapatma kapalı."
                group.identity.effect = group.reason
            } else if protected {
                group.protectionNote = closed ? "Kapatma bu sürümde kapalı"
                    : isCodexApp ? "Geliştirme işiniz için korunuyor" : "Korunuyor"
            }
            if let key = group.nameKey, let chosen = input.name(key) {
                group.name = chosen
                group.isUserNamed = true
            }
            // The app's main process is the app: same name, same target, same choices.
            group.processes = group.processes.map { process in
                guard process.id == root else { return process }
                var process = process
                process.name = group.name
                process.isUserNamed = group.isUserNamed
                process.nameKey = group.nameKey
                process.subject = group.subject
                process.suitability = group.suitability
                process.reason = group.reason
                process.identity = group.identity
                process.quit = group.quit
                process.isPassive = group.isPassive
                process.dependency = group.dependency
                process.activeReason = group.activeReason
                return process
            }
            return group
        }

        // MARK: Programs outside apps

        /// The topmost development programs get a card of their own; the rest is background.
        func taskGroups(_ unassigned: [ProcessRow]) -> [PanelGroup] {
            let byPID = Dictionary(unassigned.map { ($0.record.identity.pid, $0.record) },
                                   uniquingKeysWith: { a, _ in a })
            func isTask(_ record: ProcessRecord) -> Bool {
                family(record).map(PanelBuilder.taskFamilies.contains) == true
            }
            /// The topmost task above or at a record.
            func top(_ record: ProcessRecord) -> ProcessIdentity? {
                ([record] + record.lineage(in: byPID)).last(where: isTask)?.identity
            }
            var members: [ProcessIdentity: [ProcessRow]] = [:]
            var order: [ProcessIdentity] = []
            var rest: [ProcessRow] = []
            for row in unassigned {
                guard let root = top(row.record) else {
                    rest.append(row)
                    continue
                }
                if members[root] == nil { order.append(root) }
                members[root, default: []].append(row)
            }
            var groups: [PanelGroup] = order.compactMap { root in
                let processes = forest(members[root] ?? [], under: root) { process($0) }
                guard let first = processes.first else { return nil }
                let icon: PanelIcon = switch members[root]?.first(where: { $0.id == root }).flatMap({ family($0.record) }) {
                case .node: .symbol("network", .green)
                case .python: .symbol("chart.bar", .brown)
                case .java: .symbol("cup.and.saucer", .brown)
                case .matlab: .symbol("function", .red)
                case .codex: .symbol("chevron.left.forwardslash.chevron.right", .gray)
                case .mcpServer: .symbol("puzzlepiece.extension", .blue)
                case .buildTool: .symbol("hammer", .blue)
                case .container, .virtualMachine: .symbol("shippingbox", .indigo)
                default: .symbol("terminal", .gray)
                }
                return PanelGroup(
                    id: "task:\(root.pid):\(root.startSeconds)", name: first.name,
                    icon: first.identity.confidence == .unknown ? .symbol("questionmark", .gray) : icon,
                    identity: first.identity, quitsAsApp: false, suitability: first.suitability, reason: first.reason,
                    isUserNamed: first.isUserNamed,
                    protectionNote: first.quit == nil && processes.count > 0 && first.executable.lowercased()
                        .hasPrefix("codex") ? "Geliştirme işiniz için korunuyor" : nil,
                    processes: processes)
            }
            if !rest.isEmpty {
                groups.append(PanelGroup(
                    id: PanelBuilder.backgroundGroupID, name: "Arka plan", icon: .symbol("gearshape.2", .gray),
                    identity: PanelIdentity(owner: "Belirlenemedi", purpose: "Arka plan işleri.",
                                            effect: "", confidence: .unknown),
                    quitsAsApp: false, suitability: .review, reason: "", showsCard: false, keepsRows: true,
                    processes: rest.map { process($0) }))
            }
            return groups
        }
    }
}
