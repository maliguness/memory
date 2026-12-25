import Darwin
import Foundation

// What might be closed: how safe that looks and how much memory is at stake, kept apart. How sure
// Memory is about what something is plays no part in how safe it is. Engine only: nothing here
// feeds the interface, recommendations, protection or termination.

enum SuggestionTier: Int, CaseIterable {
    case safe, review, excluded

    var title: String {
        switch self {
        case .safe: "Güvenli"
        case .review: "İnceleme"
        case .excluded: "Öneri dışı"
        }
    }
}

/// One process as far as it could be read. nil means not read, which is never taken for idle.
struct ScoringMember {
    let identity: ProcessIdentity
    var family: ProcessFamily?
    var kind = TaskKind.unknown
    /// Seconds since it started.
    var age: Double?
    var load = TaskDetectors.Load.unobserved
    /// Seconds of quiet with the user there.
    var quietPresent: Double?
    var keepsAwake: Bool?
    var listens: Bool?
    /// In the foreground job of a terminal.
    var foregroundJob: Bool?
    var footprint: UInt64?
}

struct ScoringTarget {
    /// The target first, then everything closing it could take along.
    var members: [ScoringMember]
    let name: String
    /// nil for a single process.
    var app: AppIdentity? = nil
    /// From the existing protection rules, which always win.
    var protection: String? = nil
    /// Whether it belongs to the app in front or held. nil: not known.
    var inFront: Bool? = nil
    /// Seconds since the app was in front.
    var sinceForeground: Double? = nil
    /// Below, or started by, a live Claude Code, Claude or Codex.
    var underSession = false
    /// A piece of an app that is open.
    var partOfApp = false
    /// An app extension or XPC service, which macOS starts and ends itself, or an Apple developer component.
    var systemManaged = false
    /// The open app it is tied to.
    var host: String? = nil
    /// What the user's preferences may name it, or anything closing it would take along, by.
    var subjects: Set<PreferenceSubject> = []
}

struct Assessment {
    let tier: SuggestionTier
    /// Carries no name of anything, and nothing taken from a command line.
    let reason: String
    /// Closing safety from 0 to 1, for ordering. 0 when excluded.
    let safety: Double
    /// The footprint of all members: at most what closing could free, never a promise.
    /// nil when not all of them could be read.
    let gainCeiling: UInt64?
}

enum Scoring {
    /// Seconds. Anything started more recently is left alone.
    static let young = 600.0
    /// Seconds of quiet with the user there, and out of the foreground, before anything is safe.
    static let safeQuiet = 300.0
    static let safeUnused = 600.0

    /// Virtual machine products no detector can ask, so what they hold is never known.
    private static let unwatchedMachines: Set =
        ["com.utmapp.utm", "com.vmware.fusion", "org.virtualbox.app.virtualbox", "dev.kdrag0n.macvirt"]

    /// The detector that speaks for a family, so that a class can be ruled out with no report at hand.
    static let classes: [ProcessFamily: Detector] = [
        .claudeCode: .claudeCode, .codex: .codex, .matlab: .matlab, .container: .docker, .buildTool: .xcode,
        .python: .runtime, .node: .runtime, .java: .runtime
    ]

    private static func covering(_ target: ScoringTarget, _ reports: [DetectorReport]) -> [DetectorReport] {
        let identities = Set(target.members.map(\.identity))
        return reports.filter { !$0.members.isDisjoint(with: identities) }
    }

    private static func subjects(_ target: ScoringTarget, _ covering: [DetectorReport]) -> Set<PreferenceSubject> {
        var found = target.subjects.union(covering.map { PreferenceSubject.detector($0.detector) })
        if let app = target.app.flatMap({ PreferenceSubject.app($0.bundleID) }) { found.insert(app) }
        return found
    }

    /// Safe first, then by safety times what could be freed, less for what was turned down before.
    /// Under memory pressure the size counts for more. Neither ever moves anything between tiers.
    static func ranked(_ targets: [ScoringTarget], reports: [DetectorReport],
                       preferences: ScoringPreferences = ScoringPreferences(), pressure: Pressure? = nil,
                       at now: SuspendingClock.Instant = .now) -> [(target: ScoringTarget, assessment: Assessment)] {
        let weight = pressure == .critical ? 0.25 : pressure == .warning ? 0.5 : 1
        let scored = targets.map { target -> (target: ScoringTarget, assessment: Assessment, value: Double) in
            let item = assess(target, reports: reports, preferences: preferences, at: now)
            let turnedDown = subjects(target, covering(target, reports))
                .compactMap { preferences.dismissals[$0] }.max() ?? 0
            return (target, item, pow(item.safety, weight) * Double(item.gainCeiling ?? 0)
                        / Double(1 + max(turnedDown, 0)))
        }
        return scored.sorted {
            let a = $0.assessment, b = $1.assessment
            if a.tier != b.tier { return a.tier.rawValue < b.tier.rawValue }
            if $0.value != $1.value { return $0.value > $1.value }
            return ($0.target.members.first?.identity.pid ?? 0) < ($1.target.members.first?.identity.pid ?? 0)
        }.map { (target: $0.target, assessment: $0.assessment) }
    }

    static func assess(_ target: ScoringTarget, reports: [DetectorReport],
                       preferences: ScoringPreferences = ScoringPreferences(),
                       at now: SuspendingClock.Instant = .now) -> Assessment {
        let gain = ceiling(target.members)
        func excluded(_ reason: String) -> Assessment {
            Assessment(tier: .excluded, reason: reason, safety: 0, gainCeiling: gain)
        }
        guard let root = target.members.first else { return excluded("Süreç bulunamadı.") }
        let covering = covering(target, reports)
        // Protection speaks first, then what the user has ruled out.
        if let protection = target.protection { return excluded(protection) }
        let named = subjects(target, covering)
        if !named.isDisjoint(with: preferences.never) { return excluded("“Asla önerme” listende.") }
        if !named.isDisjoint(with: preferences.snoozed) { return excluded("Senin isteğinle ertelendi.") }
        if let reason = veto(target, root, reports: reports, covering: covering, at: now) { return excluded(reason) }

        let quiet = target.members.map { span($0.quietPresent) ?? 0 }.min() ?? 0
        let unused = span(target.sinceForeground) ?? 0
        let noPort = target.members.allSatisfy { $0.listens == false }
        let safety = 0.25 + 0.45 * min(quiet / 1_800, 1) + 0.2 * min(unused / 3_600, 1) + (noPort ? 0.1 : 0)
        func result(_ tier: SuggestionTier, _ reason: String) -> Assessment {
            Assessment(tier: tier, reason: reason, safety: safety, gainCeiling: gain)
        }

        // The only safe class: the known passive tools, alone, with nothing left unread.
        let passive = target.app.map(Policy.isPassiveUtility) == true && target.members.count == 1
        if passive, covering.isEmpty, root.kind != .unknown, target.inFront == false, root.keepsAwake == false,
           root.listens == false, root.foregroundJob == false, quiet >= safeQuiet, unused >= safeUnused {
            return preferences.readable ? result(.safe, "Yardımcı araç; uzun süredir sessiz ve kullanılmıyor.")
                : result(.review, "Tercihlerin okunamadı; güvenli öneri yapılmıyor.")
        }
        return result(.review, doubt(target, root, passive: passive, covering: covering, at: now))
    }

    private static func veto(_ target: ScoringTarget, _ root: ScoringMember, reports: [DetectorReport],
                             covering: [DetectorReport], at now: SuspendingClock.Instant) -> String? {
        let members = target.members
        func isSession(_ member: ScoringMember) -> Bool { member.family == .claudeCode || member.family == .codex }

        if members.contains(where: { $0.family == .systemService }) { return "macOS’un arka plan işi." }
        if target.inFront == true { return "Ön plandaki uygulama veya ona bağlı süreç." }
        if target.underSession { return "Canlı bir Claude veya Codex oturumunun altında çalışıyor." }
        if root.family == .codex { return "Codex’in süren işi olabilir." }
        if members.dropFirst().contains(where: isSession) { return "İçinde canlı bir Claude Code veya Codex oturumu var." }
        if root.family == .claudeCode {
            let own = reports.first { $0.detector == .claudeCode && $0.subject == root.identity }
            if own?.verdict.state == .working { return "Claude Code oturumunda görev sürüyor." }
            if own.map({ fresh($0, at: now) && $0.verdict.state == .waiting }) != true {
                return "Claude Code oturumunun boşta olduğu doğrulanamadı."
            }
        }
        if target.partOfApp { return "Açık bir uygulamanın parçası; tek başına önerilmez." }
        if target.systemManaged { return "macOS’un yönettiği uzantı, hizmet veya Apple geliştirici bileşeni." }

        let unknownMachine = "Sanal makine veya konteyner durumu doğrulanamadı."
        let bundle = target.app?.bundleID.lowercased() ?? ""
        if unwatchedMachines.contains(bundle) { return unknownMachine }
        var products = Set(covering.map(\.detector).filter { $0 == .docker || $0 == .parallels })
        if Policy.isDocker(bundle) || members.contains(where: { $0.family == .container }) { products.insert(.docker) }
        if Policy.isParallels(bundle) { products.insert(.parallels) }
        if products.isEmpty, members.contains(where: { $0.family == .virtualMachine }) { return unknownMachine }
        for product in products {
            guard let report = reports.first(where: { $0.detector == product }), fresh(report, at: now),
                  let resources = report.resources, let paused = resources.paused else { return unknownMachine }
            if resources.running > 0 || paused > 0 { return "Çalışan veya duraklatılmış sanal makine ya da konteyner var." }
        }

        let jobs: [TaskKind] = [.build, .test, .check, .packageInstall, .matlabBatch, .matlabWorker, .debugger]
        if members.contains(where: { jobs.contains($0.kind) }) {
            return "Süren bir derleme, test, kurulum, hesap veya hata ayıklama işi."
        }
        // An old "working" still counts: age only ever takes the idleness out of a report.
        if let busy = covering.first(where: { $0.verdict.state == .working }) { return busy.verdict.why }
        if members.contains(where: { $0.keepsAwake == true }) { return "Mac’in uykuya geçmesini engelliyor." }
        if members.contains(where: { $0.foregroundJob == true }) { return "Terminalde ön planda çalışıyor." }
        // Helpers of an app come and go all the time; anything else that is new is left alone.
        if members.enumerated().contains(where: { index, member in
            (index == 0 || member.family != .appHelper) && span(member.age).map({ $0 >= young }) != true
        }) { return "Son 10 dakikada başlatıldı veya ne zaman başladığı bilinmiyor." }
        if members.contains(where: { $0.load == .busy }) { return "İşlemci veya disk etkinliği var." }
        if members.contains(where: { $0.load == .unobserved }) { return "Henüz yeterince gözlenmedi." }
        return nil
    }

    /// Why it is only worth a look.
    private static func doubt(_ target: ScoringTarget, _ root: ScoringMember, passive: Bool,
                              covering: [DetectorReport], at now: SuspendingClock.Instant) -> String {
        if root.family == .claudeCode { return "Claude Code yanıt bekliyor görünüyor; kapatılırsa oturum sona erer." }
        if passive { return "Yardımcı araç; sessiz ve kullanılmadığı süre henüz doğrulanamadı." }
        // What a detector says about this very process, or about the product it is.
        if let report = covering.first(where: {
            $0.subject == root.identity || $0.subject == nil && $0.members.contains(root.identity)
        }) {
            return fresh(report, at: now) ? report.verdict.why : "Dedektör gözlemi eski; şu anki durum bilinmiyor."
        }
        if target.host != nil { return "Açık bir uygulamayla bağlantılı; kapatmak onu etkileyebilir." }
        if root.kind == .unknown { return "Ne olduğu belirlenemedi; sessizliği gereksiz olduğunu göstermez." }
        if target.members.contains(where: { $0.listens == true }) { return "Sessiz ama bir portta bağlantı bekliyor." }
        if target.app != nil { return "Uygulama sessiz; kaydedilmemiş iş olup olmadığı görülemez." }
        if root.family == .appHelper {
            return "Açık bir uygulamaya bağlı görünmüyor; bu, gereksiz olduğunu göstermez."
        }
        return "Sessiz; gerekli olup olmadığı anlaşılamaz."
    }

    private static func fresh(_ report: DetectorReport, at now: SuspendingClock.Instant) -> Bool {
        TaskDetectors.seconds(from: report.measuredAt, to: now) <= TaskDetectors.staleAfter
    }

    private static func ceiling(_ members: [ScoringMember]) -> UInt64? {
        var total: UInt64 = 0
        for member in members {
            guard let bytes = member.footprint else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
        }
        return members.isEmpty ? nil : total
    }

    private static func span(_ seconds: Double?) -> Double? {
        seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    // MARK: Collection

    /// Every app, and every process that is not an app's main one, with what the ledgers hold.
    /// Reads nothing but those ledgers and the inventory it is given.
    static func targets(records: [pid_t: ProcessRecord], apps: [WorkspaceApp], frontmost: ForegroundKey?,
                        held: ForegroundKey?, history: ForegroundHistory?, userProtected: Set<String>,
                        ledger: ProtectionLedger = .shared,
                        sources: TaskDetectors.Environment = TaskDetectors.Environment(),
                        at now: SuspendingClock.Instant = .now) -> [ScoringTarget] {
        let roots = apps.filter { !$0.isNested && !$0.backgroundOnly }.compactMap { app in
            app.root(matching: records[app.key.pid]).map { (app, $0) }
        }
        let grouping = ProcessGroups.assign(records: records, roots: roots.map(\.1),
                                            workspacePIDs: Set(apps.filter { !$0.isNested }.map(\.key.pid)))
        let protection = ProcessProtections(records: records, apps: apps, userProtected: userProtected, ledger: ledger)
        var children: [pid_t: [ProcessRecord]] = [:]
        for record in records.values {
            if let parent = record.parent(in: records) { children[parent.identity.pid, default: []].append(record) }
        }

        /// Why ending something would reach a protected process below it.
        func shields(_ below: some Sequence<ProcessRecord>) -> String? {
            below.lazy.compactMap { protection.reason(for: $0) }.first
                .map { "Kapatılırsa korunan bir süreç de etkilenir. " + $0 }
        }

        /// The given ones and everything they started, each once, in the given order first.
        func closure(_ first: [ProcessRecord]) -> [ProcessRecord] {
            var seen: Set<pid_t> = []
            var found: [ProcessRecord] = []
            var pending = Array(first.reversed())
            while let record = pending.popLast() {
                guard seen.insert(record.identity.pid).inserted else { continue }
                found.append(record)
                pending += children[record.identity.pid] ?? []
            }
            return found
        }

        func family(_ record: ProcessRecord) -> ProcessFamily? {
            sources.info(record.identity)?.family
                ?? (record.executableName == "claude" ? .claudeCode : Policy.isCodex(record) ? .codex : nil)
        }

        func member(_ record: ProcessRecord) -> ScoringMember {
            let info = sources.info(record.identity)
            let activity = sources.activity(record.identity)
            var signals = sources.signals(record.identity)
            if let read = signals?.measuredAt, TaskDetectors.seconds(from: read, to: now) > TaskDetectors.staleAfter {
                signals = nil
            }
            var foregroundJob: Bool?
            switch record.terminal {
            case .detached: foregroundJob = false
            case .attached(_, let foreground): foregroundJob = foreground == true
            case nil: foregroundJob = nil
            }
            return ScoringMember(identity: record.identity, family: family(record), kind: info?.kind ?? .unknown,
                                 age: sources.date().timeIntervalSince(record.startedAt),
                                 load: TaskDetectors.load(activity, at: now), quietPresent: activity?.quietPresent,
                                 keepsAwake: signals?.assertions.map { !$0.isDisjoint(with: TaskDetectors.wakeKinds) },
                                 listens: signals?.listening.map { !$0.isEmpty },
                                 foregroundJob: foregroundJob, footprint: record.counters?.footprint)
        }

        func isSessionHost(_ record: ProcessRecord) -> Bool {
            [.claudeCode, .codex].contains(family(record)) || record.path?.contains("/Claude.app/") == true
        }
        func underSession(_ record: ProcessRecord) -> Bool {
            if record.lineage(in: records).contains(where: isSessionHost) { return true }
            // The launcher is remembered after the parent in between has gone.
            guard let pid = sources.info(record.identity)?.launcher?.value.pid, pid != record.identity.pid,
                  let launcher = records[pid], launcher.identity.startedBeforeOrAt(record.identity) else { return false }
            return isSessionHost(launcher)
        }

        let appMembers = roots.map { app, root -> (app: WorkspaceApp, root: AppIdentity, members: [ProcessRecord]) in
            let main = records[root.pid].map { [$0] } ?? []
            return (app, root.identity, closure(main + grouping.groups[root.pid, default: []]))
        }
        var front: Set<pid_t> = []
        var host: [pid_t: String] = [:]
        var hostID: [pid_t: String] = [:]
        for entry in appMembers {
            let inFront = entry.app.key == frontmost || entry.app.key == held
            for record in entry.members {
                if inFront { front.insert(record.identity.pid) }
                host[record.identity.pid] = entry.app.name
                hostID[record.identity.pid] = entry.app.bundleID
            }
        }
        /// By its own app, the open app it is tied to and its class.
        func named(_ members: [ProcessRecord]) -> Set<PreferenceSubject> {
            var found: Set<PreferenceSubject> = []
            for record in members {
                for id in [sources.info(record.identity)?.bundleID, hostID[record.identity.pid]] {
                    if let subject = id.flatMap(PreferenceSubject.app) { found.insert(subject) }
                }
                if let detector = family(record).flatMap({ classes[$0] }) { found.insert(.detector(detector)) }
            }
            return found
        }
        /// A protected app stays protected for what it left behind after closing.
        func listed(_ members: [ProcessRecord]) -> String? {
            members.contains { sources.info($0.identity)?.bundleID.map(userProtected.contains) == true }
                ? "Korumalı uygulamalar listesinde." : nil
        }
        func inFront(_ pid: pid_t) -> Bool? { frontmost == nil ? nil : front.contains(pid) }
        func systemManaged(_ record: ProcessRecord) -> Bool {
            guard let path = record.path else { return false }
            return path.contains(".appex/") || path.contains(".xpc/") || path.hasPrefix("/Library/Developer/")
        }

        var targets = appMembers.map { entry in
            let identity = entry.root
            let record = records[identity.process.pid]
            // The app rule knows which system paths are fine for the app itself; the process rules
            // speak for everything else it would take along.
            let reason = Policy.protection(
                for: identity, name: entry.app.name,
                flaggedSystem: (record?.flags ?? 0) & UInt32(PROC_FLAG_SYSTEM) != 0,
                prohibited: entry.app.backgroundOnly, userProtected: userProtected.contains(entry.app.bundleID),
                codexHost: entry.members.contains { protection.isCodexBound($0.identity.pid) })
                ?? shields(entry.members.dropFirst()) ?? listed(entry.members)
            let unused = history?.unused(of: entry.app.key, at: sources.date())
            return ScoringTarget(members: entry.members.map(member), name: entry.app.name, app: identity,
                                 protection: reason, inFront: inFront(identity.process.pid), sinceForeground: unused,
                                 underSession: record.map(underSession) == true,
                                 systemManaged: record.map(systemManaged) == true, subjects: named(entry.members))
        }

        let mains = Set(roots.map(\.1.pid))
        for record in records.values where !mains.contains(record.identity.pid) {
            let members = closure([record])
            let reason = protection.reason(for: record) ?? shields(members.dropFirst()) ?? listed(members)
            let bundled = apps.contains { record.path?.hasPrefix($0.bundlePath + "/") == true }
            targets.append(ScoringTarget(
                members: members.map(member),
                name: sources.info(record.identity)?.taskName.value ?? record.executableName,
                protection: reason, inFront: inFront(record.identity.pid), underSession: underSession(record),
                partOfApp: bundled || family(record) == .appHelper && host[record.identity.pid] != nil,
                systemManaged: systemManaged(record), host: host[record.identity.pid], subjects: named(members)))
        }
        return targets
    }
}
