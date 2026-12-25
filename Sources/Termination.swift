import AppKit
import Foundation

enum QuitOutcome: Equatable {
    case closed
    case blocked(String)
    case rejected
    case waiting
}

@MainActor
struct Termination {
    let workspace: NSWorkspace

    func request(target: AppIdentity, original: NSRunningApplication, force: Bool,
                 protectedIDs: () -> Set<String>, heldForeground: () -> ForegroundKey?,
                 riskConfirmed: Bool = false, timeout: Duration = .seconds(8)) async -> QuitOutcome {
        guard original.processIdentifier == target.process.pid, !original.isTerminated else {
            return .blocked("Uygulama artık çalışmıyor.")
        }

        let apps = workspace.runningApplications.compactMap(WorkspaceApp.init)
        let protectedAtRequest = protectedIDs()
        let (hostsCodex, isDesktopSession) = await Task.detached(priority: .utility) { () -> (Bool, Bool) in
            let records = ProcessRecord.collect()
            guard let current = records[target.process.pid], current.identity == target.process,
                  current.path == target.executablePath else { return (true, false) }
            let protection = ProcessProtections(records: records, apps: apps, userProtected: protectedAtRequest)
            let roots = apps.compactMap { $0.root(matching: records[$0.key.pid]) }
            let grouping = ProcessGroups.assign(records: records, roots: roots,
                                                workspacePIDs: Set(apps.filter { !$0.isNested }.map(\.key.pid)))
            return (protection.isCodexBound(target.process.pid)
                || grouping.groups[target.process.pid, default: []].contains { protection.isCodexBound($0.identity.pid) },
                    DesktopSessionGuard.holds(current, in: records, session: DesktopSessionGuard.recorded))
        }.value

        guard !original.isTerminated,
              let live = NSRunningApplication(processIdentifier: target.process.pid), live == original,
              let app = WorkspaceApp(live), app.key.launchDate == target.launchDate,
              app.bundleID == target.bundleID, app.bundlePath == target.bundlePath,
              app.executablePath == (target.launchExecutablePath ?? target.executablePath),
              let info = ProcessRecord.bsdInfo(target.process.pid), ProcessRecord.identity(info) == target.process,
              info.pbi_ruid == getuid(),
              ProcessRecord.executablePath(target.process.pid) == target.executablePath else {
            return .blocked("Uygulama kimliği değişti veya yeniden doğrulanamadı.")
        }

        if let reason = Policy.protection(
            for: target, name: app.name,
            flaggedSystem: info.pbi_flags & UInt32(PROC_FLAG_SYSTEM) != 0,
            prohibited: app.backgroundOnly || !live.isFinishedLaunching,
            userProtected: protectedIDs().contains(target.bundleID), codexHost: hostsCodex
        ) {
            return .blocked(reason)
        }
        if let refusal = DesktopSessionGuard.appRefusal(target, held: isDesktopSession, force: force,
                                                        riskConfirmed: riskConfirmed) {
            return .blocked(refusal)
        }

        let active = live.isActive || app.key == workspace.frontmostApplication.flatMap(ForegroundKey.init)
            || app.key == heldForeground()
        guard riskConfirmed || (!active && Policy.isPassiveUtility(target)) else {
            return .blocked(active ? "Uygulama ön planda. Açık onay gerekiyor." : "Görev durumu belirsiz. Açık onay gerekiyor.")
        }

        // Recheck the kernel identity immediately before using the original Launch Services object.
        guard !original.isTerminated, let final = ProcessRecord.bsdInfo(target.process.pid),
              ProcessRecord.identity(final) == target.process else {
            return .blocked("Süreç artık aynı uygulama örneğine ait değil.")
        }
        let sent = force ? original.forceTerminate() : original.terminate()
        if original.isTerminated { return .closed }
        guard sent else { return .rejected }

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
            if original.isTerminated { return .closed }
            // Kernel confirmation also handles delayed Launch Services notifications.
            if let current = ProcessRecord.bsdInfo(target.process.pid), ProcessRecord.identity(current) != target.process {
                return .closed
            }
        }
        return original.isTerminated ? .closed : .waiting
    }
}

struct ProcessAuditIdentity: Equatable {
    let pid: pid_t
    let uid: uid_t
    let version: UInt32

    static func read(_ pid: pid_t) -> (identity: Self, token: audit_token_t)? {
        var port: mach_port_name_t = 0
        guard pid > 1, task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        let capacity = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity, token.val.5 == UInt32(pid), token.val.7 != 0 else { return nil }
        return (Self(pid: pid, uid: token.val.1, version: token.val.7), token)
    }
}

struct ProcessTarget: Equatable {
    let process: ProcessIdentity
    let path: String
    let audit: ProcessAuditIdentity

    private typealias Signal = @convention(c) (UnsafeMutablePointer<audit_token_t>, Int32) -> Int32
    // SDK-private libproc entry point. Resolve it at runtime and fail closed if unavailable.
    private static let signal: Signal? = {
        guard let image = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(image, "proc_signal_with_audittoken") else { return nil }
        return unsafeBitCast(symbol, to: Signal.self)
    }()

    static func isVerifiedIdleUtility(_ record: ProcessRecord, hasChildren: Bool) -> Bool {
        guard record.path == "/bin/sleep", record.parent == 1, !hasChildren,
              let info = ProcessRecord.bsdInfo(record.identity.pid), ProcessRecord.identity(info) == record.identity,
              info.pbi_ppid == 1, info.e_tdev == UInt32.max, info.pbi_uid == getuid(),
              info.pbi_ruid == getuid(), standaloneDescriptors(record.identity.pid) else { return false }
        return true
    }

    private static func standaloneDescriptors(_ pid: pid_t) -> Bool {
        // A pipe, socket or extra descriptor can tie an apparently detached utility
        // to another job. Fail closed if the descriptor inventory is unavailable.
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 8)
        let byteCount = files.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard byteCount > 0, Int(byteCount) % stride == 0, Int(byteCount) / stride <= 3 else { return false }
        return files.prefix(Int(byteCount) / stride).allSatisfy {
            (0...2).contains($0.proc_fd) && $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE)
        }
    }

    static func capture(_ record: ProcessRecord) -> Self? {
        guard signal != nil, let path = record.path, record.identity.uid == getuid(),
              let audit = ProcessAuditIdentity.read(record.identity.pid)?.identity, audit.uid == getuid(),
              let current = ProcessRecord.bsdInfo(record.identity.pid), current.pbi_ruid == getuid(),
              ProcessRecord.identity(current) == record.identity else { return nil }
        return Self(process: record.identity, path: path, audit: audit)
    }

    func request(protectedIDs: Set<String> = [], riskConfirmed: Bool = true, force: Bool = false,
                 timeout: Duration = .seconds(6)) async -> QuitOutcome {
        let pid = process.pid
        let records = ProcessRecord.collect()
        let apps = NSWorkspace.shared.runningApplications.compactMap(WorkspaceApp.init)
        let protection = ProcessProtections(records: records, apps: apps, userProtected: protectedIDs)
        guard let current = records[pid], current.identity == process, current.path == path,
              let signal = Self.signal else { return .blocked("Süreç kimliği yeniden doğrulanamadı.") }
        if let reason = protection.reason(for: current) { return .blocked(reason) }
        if apps.contains(where: { !$0.isNested && !$0.backgroundOnly && $0.root(matching: current) != nil }) {
            return .blocked("Bu süreç artık ana uygulama olarak kayıtlı. Uygulama satırını kullan.")
        }
        let hasChildren = records.values.contains { $0.parent == pid && $0.identity != process }
        guard riskConfirmed || Self.isVerifiedIdleUtility(current, hasChildren: hasChildren) else {
            return .blocked("Süreç durumu değişti. Açık onay gerekiyor.")
        }
        guard let liveAudit = ProcessAuditIdentity.read(pid), liveAudit.identity == audit,
              let final = ProcessRecord.bsdInfo(pid), ProcessRecord.identity(final) == process,
              final.pbi_ruid == getuid(), ProcessRecord.executablePath(pid) == path else {
            return .blocked("Süreç kimliği veya sahibi değişti.")
        }

        // The kernel resolves the target by PID and PID version in one operation.
        var token = liveAudit.token
        guard signal(&token, force ? SIGKILL : SIGTERM) == 0 else { return .rejected }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let live = ProcessAuditIdentity.read(pid), live.identity != audit { return .closed }
            if ProcessRecord.bsdInfo(pid) == nil, kill(pid, 0) == -1, errno == ESRCH { return .closed }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return .waiting
    }
}

struct QuitTarget: Equatable {
    enum Route: Equatable {
        case application(AppIdentity)
        case process(ProcessTarget)
    }

    let route: Route
    let name: String
    var identity: ProcessIdentity {
        switch route {
        case .application(let app): app.process
        case .process(let process): process.process
        }
    }
    var label: String { "\(name) (PID \(identity.pid))" }
    var isClaudeApp: Bool {
        if case .application(let app) = route { DesktopSessionGuard.isApplication(app) } else { false }
    }
}
