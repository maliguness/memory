import AppKit
import Foundation

struct ForegroundKey: Hashable {
    let pid: pid_t
    let launchDate: Date

    init(pid: pid_t, launchDate: Date) {
        self.pid = pid
        self.launchDate = launchDate
    }

    init?(_ app: NSRunningApplication) {
        guard let launchDate = app.launchDate else { return nil }
        self.init(pid: app.processIdentifier, launchDate: launchDate)
    }
}

struct WorkspaceApp {
    let key: ForegroundKey
    let name: String
    let bundleID: String
    let bundlePath: String
    let executablePath: String
    let prohibited: Bool
    let regular: Bool
    let isPrimaryApplication: Bool

    var isNested: Bool { bundlePath.dropLast(4).contains(".app/") }
    var backgroundOnly: Bool { prohibited && !isPrimaryApplication }

    init?(_ app: NSRunningApplication) {
        guard !app.isTerminated, let key = ForegroundKey(app),
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty,
              let bundle = app.bundleURL, bundle.pathExtension == "app",
              let executable = app.executableURL else { return nil }

        // File URLs can normalize /private/var to /var, while proc_pidpath uses
        // the kernel path. Resolve both workspace paths using Darwin's spelling.
        guard let bundlePath = Self.realPath(bundle.path),
              let executablePath = Self.realPath(executable.path),
              executablePath.hasPrefix(bundlePath + "/") else { return nil }

        self.key = key
        self.name = app.localizedName ?? bundle.deletingPathExtension().lastPathComponent
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        self.executablePath = executablePath
        self.prohibited = app.activationPolicy == .prohibited
        self.regular = app.activationPolicy == .regular
        // Launch Services sometimes reports .prohibited even for Chrome's primary
        // executable. Verify the outer APPL bundle and its declared entry point.
        let info = Bundle(url: URL(fileURLWithPath: bundlePath))
        self.isPrimaryApplication = !bundlePath.dropLast(4).contains(".app/")
            && info?.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL"
            && info?.executableURL.flatMap { Self.realPath($0.path) } == executablePath
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    func root(matching record: ProcessRecord?) -> AppRoot? {
        guard let record, record.identity.pid == key.pid, let path = record.path else { return nil }
        let matlabLauncher = regular && bundleID.lowercased() == "com.mathworks.matlab" && record.isMATLABEntry
            && path == bundlePath + "/bin/maca64/MATLAB"
            && executablePath == bundlePath + "/Contents/MacOS/MATLAB_maca64"
        guard path == executablePath || matlabLauncher else { return nil }
        if record.isMATLABEntry && !regular { return nil }
        guard abs(key.launchDate.timeIntervalSince(record.startedAt)) < 2 else { return nil }
        return AppRoot(identity: AppIdentity(process: record.identity, bundleID: bundleID,
                                            bundlePath: bundlePath, executablePath: path, launchDate: key.launchDate,
                                            launchExecutablePath: matlabLauncher ? executablePath : nil))
    }
}

struct ApplicationRow: Identifiable {
    let app: WorkspaceApp
    let identity: AppIdentity?
    let knownBytes: UInt64?
    let missingMeasures: Int
    let processCount: Int
    let lastForeground: Date?
    let isFrontmost: Bool
    let recommendation: Recommendation
    let tree: [ProcessRow]
    let target: QuitTarget?

    var id: ForegroundKey { app.key }
}

struct ApplicationSample {
    let rows: [ApplicationRow]
    let background: [ProcessRow]
    let allProcesses: [ProcessRow]
    let contexts: [ProcessIdentity: ProcessContext]
    let paths: [ProcessIdentity: String]
    let counters: [ProcessIdentity: ProcessCounters]
    let timestamp: ContinuousClock.Instant
    let docker: DockerStatus
    let dockerCheckedAt: ContinuousClock.Instant?
    let parallels: ParallelsStatus
    let parallelsCheckedAt: ContinuousClock.Instant?

    struct Suggestion: Identifiable {
        let target: QuitTarget
        let recommendation: Recommendation
        let bytes: UInt64
        var id: ProcessIdentity { target.identity }
    }

    var suggestions: [Suggestion] {
        // Both the label and the button are backed by the same PID-bound target.
        allProcesses.compactMap { row in
            guard row.recommendation.kind == .candidate, let target = row.target else { return nil }
            return Suggestion(target: target, recommendation: row.recommendation, bytes: row.record.counters?.footprint ?? 0)
        }
    }

    static func collect(apps: [WorkspaceApp], frontmost: ForegroundKey?, heldForeground: ForegroundKey?,
                        lastForeground: [ForegroundKey: Date], protectedIDs: Set<String>,
                        previous: Self?, records: [pid_t: ProcessRecord]? = nil) -> Self {
        let timestamp = ContinuousClock.now
        let records = records ?? ProcessRecord.collect()
        let roots = apps.filter { !$0.isNested && !$0.backgroundOnly }.compactMap { app in
            app.root(matching: records[app.key.pid]).map { (app, $0) }
        }
        let grouping = ProcessGroups.assign(records: records, roots: roots.map(\.1),
                                             workspacePIDs: Set(apps.filter { !$0.isNested }.map(\.key.pid)))
        let protection = ProcessProtections(records: records, apps: apps, userProtected: protectedIDs)

        var docker: DockerStatus = .unknown
        var dockerCheckedAt: ContinuousClock.Instant?
        if roots.contains(where: { Policy.isDocker($0.0.bundleID) }) {
            if let previous, let checked = previous.dockerCheckedAt, checked.duration(to: timestamp) < .seconds(20) {
                docker = previous.docker
                dockerCheckedAt = checked
            } else {
                docker = ResourceQuery.containers.record(otherwise: .unknown) {
                    let status = DockerStatus.checkLocal()
                    // This count leaves paused containers out.
                    if case .running(let count) = status { return (status, OpenResources(running: count, paused: nil)) }
                    return (status, nil)
                }
                dockerCheckedAt = timestamp
            }
        }
        var parallels: ParallelsStatus = .unknown
        var parallelsCheckedAt: ContinuousClock.Instant?
        if roots.contains(where: { Policy.isParallels($0.0.bundleID) }) {
            if let previous, let checked = previous.parallelsCheckedAt, checked.duration(to: timestamp) < .seconds(15) {
                parallels = previous.parallels
                parallelsCheckedAt = checked
            } else {
                parallels = ResourceQuery.machines.record(otherwise: .unknown) { ParallelsStatus.read() }
                parallelsCheckedAt = timestamp
            }
        }
        let elapsed = previous.map { $0.timestamp.duration(to: timestamp).components }
        let seconds = elapsed.map { Double($0.seconds) + Double($0.attoseconds) / 1e18 } ?? 0
        let contexts = Dictionary(uniqueKeysWithValues: records.values.map { record in
            let id = record.identity
            return (id, ProcessContext.read(record, previous: previous?.contexts[id], previousPath: previous?.paths[id]))
        })
        let paths = Dictionary(uniqueKeysWithValues: records.values.compactMap { record in
            record.path.map { (record.identity, $0) }
        })
        let lineage = records.mapValues { $0.lineage(in: records) }
        let parents = Set(records.values.compactMap { $0.parent(in: records)?.identity.pid })
        let activity = records.mapValues { Policy.observedActivity($0, previous: previous?.counters[$0.identity], seconds: seconds) }
        let activeAncestors = Set(activity.filter { $0.value == .active }.keys.flatMap { pid in
            lineage[pid, default: []].map(\.identity.pid)
        })
        var previousTargets: [ProcessIdentity: ProcessTarget] = [:]
        for row in previous?.allProcesses ?? [] {
            if case .process(let target)? = row.target?.route { previousTargets[row.id] = target }
        }
        let registered = Dictionary(apps.map { ($0.key.pid, $0.name) }, uniquingKeysWith: { name, _ in name })

        func tree(_ processes: [ProcessRecord], app: WorkspaceApp? = nil, root: AppIdentity? = nil,
                  rootRecommendation: Recommendation? = nil, rootTarget: QuitTarget? = nil) -> [ProcessRow] {
            ProcessTree.ordered(processes).map { record, depth in
                let id = record.identity
                let ancestors = lineage[id.pid, default: []]
                var context = contexts[id] ?? ProcessContext(role: .other, session: nil)
                let related = ancestors.first {
                    let role = contexts[$0.identity]?.role
                    return role == .claude || role == .mcp || role == .matlab || role == .matlabEngine
                }
                if context.session == nil, let related, let session = contexts[related.identity]?.session {
                    context = ProcessContext(role: context.role, session: "Üst oturum: " + session)
                }
                let owner = app?.name
                let dependency: String?
                if let related, let role = contexts[related.identity]?.role {
                    dependency = "\(role.rawValue) PID \(related.identity.pid) ile süreç bağı var. Bu oturum etkilenebilir."
                } else if let owner, id != root?.process {
                    dependency = "\(owner) ile süreç bağı var. Ana uygulama veya diğer oturumlar etkilenebilir."
                } else if parents.contains(id.pid) {
                    dependency = "Bu sürecin bağlı işleri var. Alt PID’lere ayrı bir sinyal gönderilmeyecek."
                } else if record.parent > 1 {
                    dependency = "Üst süreç veya bu sürece bağlı oturumlar etkilenebilir."
                } else {
                    dependency = nil
                }
                let decision: Recommendation
                let target: QuitTarget?
                if id == root?.process {
                    decision = rootRecommendation ?? Recommendation(kind: .caution, reason: "Görev durumu doğrulanamadı.")
                    target = rootTarget
                } else {
                    let hardReason = protection.reason(for: record)
                    let prior = previousTargets[id].flatMap { $0.path == record.path ? $0 : nil }
                    let captured = hardReason == nil ? (prior ?? ProcessTarget.capture(record)) : nil
                    let reason = hardReason ?? (captured == nil ? "Sahiplik veya sinyal kimliği doğrulanamadı." : nil)
                    let knownIdle = captured != nil && owner == nil && !parents.contains(id.pid)
                        && record.path == "/bin/sleep" && ProcessTarget.isVerifiedIdleUtility(record, hasChildren: false)
                    decision = Policy.processRecommendation(record, context: context, protection: reason,
                        knownIdle: knownIdle, activity: activity[id.pid] ?? .unknown, activeChild: activeAncestors.contains(id.pid))
                    target = captured.map {
                        QuitTarget(route: .process($0), name: record.isMATLABEntry ? context.role.rawValue : record.name)
                    }
                }
                return ProcessRow(record: record, depth: depth, parentName: record.parent(in: records)?.name,
                                  context: context, cpu: Policy.cpuPercent(record, previous: previous?.counters[id], seconds: seconds),
                                  recommendation: decision, target: target,
                                  owner: owner ?? registered[id.pid], dependency: dependency)
            }
        }

        let rows = roots.map { app, root in
            let processes = grouping.groups[root.pid, default: []]
            let footprints = processes.compactMap { $0.counters?.footprint }
            let active = app.key == frontmost || app.key == heldForeground
            let identity = root.identity
            let record = records[root.pid]
            let hardProtection = Policy.protection(for: identity, name: app.name,
                flaggedSystem: (record?.flags ?? 0) & UInt32(PROC_FLAG_SYSTEM) != 0,
                prohibited: app.backgroundOnly, userProtected: protectedIDs.contains(app.bundleID),
                codexHost: protection.isCodexBound(root.pid)
                    || processes.contains { protection.isCodexBound($0.identity.pid) })
            let relatedTasks = grouping.unassigned.contains { record in
                record.path?.hasPrefix(app.bundlePath + "/") == true
                    || lineage[record.identity.pid, default: []].contains { $0.identity.pid == root.pid }
            }
            let observedProcesses = processes + records.values.filter { record in
                record.identity.pid != root.pid
                    && lineage[record.identity.pid, default: []].contains { $0.identity.pid == root.pid }
                    && !processes.contains { $0.identity == record.identity }
            }
            let decision = Policy.recommend(app: identity, name: app.name, protection: hardProtection,
                processes: observedProcesses, previous: previous?.counters ?? [:], seconds: seconds,
                docker: docker, parallels: parallels, frontmost: active, relatedTasks: relatedTasks)
            let target = hardProtection == nil ? QuitTarget(route: .application(identity), name: app.name) : nil
            return ApplicationRow(app: app, identity: identity, knownBytes: footprints.isEmpty ? nil : footprints.reduce(0, +),
                                  missingMeasures: processes.count - footprints.count, processCount: processes.count,
                                  lastForeground: lastForeground[app.key], isFrontmost: app.key == frontmost,
                                  recommendation: decision,
                                  tree: tree(processes, app: app, root: identity, rootRecommendation: decision, rootTarget: target),
                                  target: target)
        }.sorted {
            switch ($0.knownBytes, $1.knownBytes) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending
            }
        }
        let background = tree(grouping.unassigned)
        let all = (rows.flatMap(\.tree) + background).sorted {
            let first = $0.record.counters?.footprint ?? 0
            let second = $1.record.counters?.footprint ?? 0
            return first == second ? $0.id.pid < $1.id.pid : first > second
        }
        let counters = Dictionary(uniqueKeysWithValues: records.values.compactMap { record in
            record.counters.map { (record.identity, $0) }
        })
        return Self(rows: rows, background: background, allProcesses: all, contexts: contexts, paths: paths,
                    counters: counters, timestamp: timestamp, docker: docker, dockerCheckedAt: dockerCheckedAt,
                    parallels: parallels, parallelsCheckedAt: parallelsCheckedAt)
    }
}
