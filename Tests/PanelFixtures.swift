import Darwin
import Foundation

// A made-up Mac for the panel: no process here exists, and nothing built from it is ever signalled.

extension WorkspaceApp {
    init(fixture name: String, bundleID: String, bundlePath: String, pid: pid_t) {
        key = ForegroundKey(pid: pid, launchDate: Date(timeIntervalSince1970: 1_000))
        self.name = name
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        executablePath = bundlePath + "/Contents/MacOS/" + name
        prohibited = false
        regular = true
        isPrimaryApplication = true
    }
}

enum PanelFixtures {
    static let megabyte: UInt64 = 1_048_576

    static func identity(_ pid: pid_t) -> ProcessIdentity {
        ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 1_000 + UInt64(pid), startMicros: 0)
    }

    static func record(_ pid: pid_t, _ parent: pid_t, _ path: String, _ megabytes: UInt64?) -> ProcessRecord {
        ProcessRecord(identity: identity(pid), parent: parent, flags: 0, path: path,
                      name: (path as NSString).lastPathComponent,
                      counters: megabytes.map {
                          ProcessCounters(footprint: $0 * megabyte, cpu: 0, diskRead: 0, diskWrite: 0)
                      })
    }

    static func target(_ record: ProcessRecord) -> QuitTarget {
        QuitTarget(route: .process(ProcessTarget(
            process: record.identity, path: record.path ?? "",
            audit: ProcessAuditIdentity(pid: record.identity.pid, uid: getuid(), version: 1))),
            name: record.executableName)
    }

    static func row(_ record: ProcessRecord, quits: Bool = false, parent: String? = nil,
                    owner: String? = nil, reason: String? = nil, passive: Bool = false) -> ProcessRow {
        ProcessRow(record: record, depth: 0, parentName: parent,
                   context: ProcessContext(role: .claude, session: nil), cpu: 1.5,
                   recommendation: Recommendation(
                       kind: passive ? .candidate : quits ? .caution : .protected,
                       reason: reason ?? (quits ? "Görev durumu doğrulanamadı." : "Sistem süreci korunuyor.")),
                   target: quits ? target(record) : nil, owner: owner, dependency: nil)
    }

    static func app(_ name: String, _ bundleID: String, _ path: String, rows: [ProcessRow], quits: Bool = true,
                    reason: String = "Görev durumu belirsiz.") -> ApplicationRow {
        let root = rows[0].record.identity
        let app = WorkspaceApp(fixture: name, bundleID: bundleID, bundlePath: path, pid: root.pid)
        let identity = AppIdentity(process: root, bundleID: bundleID, bundlePath: path,
                                   executablePath: app.executablePath, launchDate: app.key.launchDate)
        return ApplicationRow(
            app: app, identity: identity, knownBytes: nil, missingMeasures: 0, processCount: rows.count,
            lastForeground: nil, isFrontmost: false,
            recommendation: Recommendation(kind: quits ? .caution : .protected, reason: reason), tree: rows,
            target: quits ? QuitTarget(route: .application(identity), name: name) : nil)
    }

    static func sample(_ apps: [ApplicationRow], background: [ProcessRow],
                       extra: [ProcessRow] = []) -> ApplicationSample {
        ApplicationSample(rows: apps, background: background,
                          allProcesses: apps.flatMap(\.tree) + background + extra,
                          contexts: [:], paths: [:], counters: [:], timestamp: .now, docker: .unknown,
                          dockerCheckedAt: nil, parallels: .unknown, parallelsCheckedAt: nil)
    }

    static func session(_ rows: [ProcessRow], title: String?, project: String?, state: SessionState,
                        origin: SessionOrigin = .desktop, verified: Bool = true) -> SessionEntry {
        let members = rows.enumerated().map { index, row in
            SessionMember(record: row.record, depth: index == 0 ? 0 : 1,
                          family: index == 0 ? .claudeCode : .node, link: .tree, parentName: row.parentName)
        }
        return SessionEntry(
            id: rows[0].id, title: title, origin: SessionClaim(origin, .verified, "Kaydından."),
            identification: SessionClaim(verified, verified ? .verified : .unknown,
                                         verified ? "Oturum kaydı doğrulandı." : "Oturum kaydı bulunamadı."),
            interactive: true, sessionID: verified ? Opaque("session-\(rows[0].id.pid)") : nil, hostID: nil,
            project: SessionClaim(project.map { SessionProject(key: Opaque($0), name: $0, basis: .marked) },
                                  .verified, "Proje klasöründen."),
            members: members,
            memory: SessionClaim(SessionMemory(members.map(\.footprint)), .verified, "Ölçülen süreçler."),
            state: SessionClaim(state, .likely, "Oturum kaydındaki duruma göre."))
    }

    static func info(_ family: ProcessFamily, _ kind: TaskKind, _ name: String, project: String? = nil,
                     launcher: String? = nil, ports: [UInt16] = []) -> ProcessIdentityInfo {
        var info = ProcessIdentityInfo(family: family, kind: kind, taskName: Claim(name, .likely))
        info.project = project.map { Claim($0, .verified) }
        info.launcher = launcher.map { Claim(Launcher(name: $0, pid: nil), .verified) }
        info.ports = ports
        return info
    }

    static func ranked(_ row: ProcessRow, _ tier: SuggestionTier, _ reason: String,
                       members: [ProcessRow] = [], app: AppIdentity? = nil)
        -> (target: ScoringTarget, assessment: Assessment) {
        let all = ([row] + members).map { ScoringMember(identity: $0.id, family: nil) }
        return (ScoringTarget(members: all, name: row.record.executableName, app: app),
                Assessment(tier: tier, reason: reason, safety: tier == .safe ? 0.8 : tier == .review ? 0.4 : 0,
                           gainCeiling: nil))
    }

    // MARK: The whole Mac

    /// The scene with more to review than is listed: seven that hold enough and four that hold little
    /// (one of them unreadable), mixed in the engine's order.
    static func crowded() -> Scene {
        var scene = scene()
        let sizes: [(pid_t, UInt64?)] = [(820, 400), (821, 40), (822, 300), (823, 99), (824, 200), (825, 100),
                                         (826, 150), (827, nil), (828, 0), (829, 120), (830, 110)]
        let rows = sizes.map { row(record($0.0, 1, "/opt/homebrew/bin/node", $0.1), quits: true) }
        scene.sample = sample(scene.sample.rows, background: scene.sample.background + rows,
                              extra: scene.sample.allProcesses.filter { kept in
                                  !(scene.sample.rows.flatMap(\.tree) + scene.sample.background)
                                      .contains { $0.id == kept.id }
                              })
        scene.ranked += rows.map { ranked($0, .review, "Bir süredir iş yapmıyor görünüyor.") }
        return scene
    }

    static let secretTitle = "Bellek paneli entegrasyonu"

    /// The scene with what sessions left behind: 850 (over 851), 853 and 854 from ones that are gone, 852
    /// from 201, and 702 inside Safari. The engine calls 850 safe and 852 worth a look.
    static func leftovers() -> Scene {
        var scene = scene()
        let node = "/opt/homebrew/bin/node"
        let rows = [
            row(record(850, 1, node, 320), quits: true),
            row(record(851, 850, "/opt/homebrew/bin/esbuild", 45), quits: true, parent: "node"),
            row(record(852, 1, node, 480), quits: true),
            row(record(853, 1, "/usr/local/bin/codex", 150), reason: "Aktif Codex geliştirme zinciri korunuyor."),
            row(record(854, 1, "/Users/demo/.local/bin/claude", 90), reason: DesktopSessionGuard.reason)]
        let inSafari = row(record(702, 1, "/Applications/Safari.app/Contents/XPCServices/Helper", 70), quits: true)
        let apps = scene.sample.rows.map { row in
            row.app.name == "Safari" ? app(row.app.name, row.app.bundleID, row.app.bundlePath,
                                           rows: row.tree + [inSafari]) : row
        }
        let own = Set(scene.sessions.sessions.flatMap(\.members).map(\.record.identity))
        scene.sample = sample(apps, background: scene.sample.background + rows,
                              extra: scene.sample.allProcesses.filter { own.contains($0.id) })
        scene.sessions = SessionSnapshot(sessions: scene.sessions.sessions, shared: [],
                                         detached: (rows + [inSafari]).map { row in
            SessionMember(record: row.record, depth: row.id.pid == 851 ? 1 : 0, family: .node, link: .remembered,
                          parentName: row.parentName, session: row.id.pid == 852 ? identity(201) : nil)
        })
        scene.ranked += [ranked(rows[0], .safe, "Arka planda ve sakin.", members: [rows[1]]),
                         ranked(rows[2], .review, "Bir süredir iş yapmıyor görünüyor.")]
        return scene
    }

    struct Scene {
        var sample: ApplicationSample
        var sessions: SessionSnapshot
        var ranked: [(target: ScoringTarget, assessment: Assessment)]
        var infos: [pid_t: ProcessIdentityInfo]

        func input(names: [NameKey: String] = [:],
                   activity: @escaping (ProcessIdentity) -> ProcessActivity? = { _ in nil }) -> PanelInput {
            PanelInput(sample: sample, sessions: sessions, ranked: ranked,
                       info: { [infos] in infos[$0.pid] }, activity: activity, name: { names[$0] },
                       commandKey: { _ in nil })
        }
    }

    static func scene() -> Scene {
        let claudePath = "/Applications/Claude.app"
        let claude = [row(record(100, 1, claudePath + "/Contents/MacOS/Claude", 620), quits: true),
                      row(record(101, 100, claudePath + "/Contents/Frameworks/Claude Helper", 310), parent: "Claude")]
        let cli = "/Users/demo/Library/Application Support/Claude/claude-code/1.0/claude.app/Contents/MacOS/claude"
        let first = [row(record(201, 100, cli, 540), parent: "Claude", reason: DesktopSessionGuard.reason),
                     row(record(202, 201, "/opt/homebrew/bin/node", 210), quits: true, parent: "claude"),
                     row(record(203, 202, "/opt/homebrew/bin/python3", 95), quits: true, parent: "node")]
        let second = [row(record(301, 1, "/Users/demo/.local/bin/claude", 380), quits: true, parent: "zsh")]
        let third = [row(record(401, 100, cli, 120), parent: "Claude", reason: DesktopSessionGuard.reason)]

        let safari = [row(record(700, 1, "/Applications/Safari.app/Contents/MacOS/Safari", 1_450), quits: true),
                      row(record(701, 700, "/Applications/Safari.app/Contents/XPCServices/WebContent", 830),
                          parent: "Safari")]
        let preview = [row(record(710, 1, "/System/Applications/Preview.app/Contents/MacOS/Preview", 64),
                           quits: true)]
        let codexReason = "Aktif Codex geliştirme zinciri korunuyor."
        let xcode = [row(record(900, 1, "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit", 410),
                         reason: codexReason),
                     row(record(901, 900, "/usr/local/bin/codex", 260), parent: "TextEdit")]

        let node = [row(record(500, 1, "/opt/homebrew/bin/node", 690), quits: true),
                    row(record(501, 500, "/opt/homebrew/bin/esbuild", 55), quits: true, parent: "node")]
        let python = [row(record(600, 1, "/opt/homebrew/bin/python3", 38), quits: true)]
        let system = [row(record(800, 1, "/usr/sbin/cfprefsd", 12))]

        let apps = [app("Claude", "com.anthropic.claudefordesktop", claudePath, rows: claude),
                    app("Safari", "com.apple.Safari", "/Applications/Safari.app", rows: safari),
                    app("Önizleme", "com.apple.Preview", "/System/Applications/Preview.app", rows: preview),
                    app("TextEdit", "com.apple.TextEdit", "/System/Applications/TextEdit.app", rows: xcode,
                        quits: false, reason: codexReason)]
        let sessions = SessionSnapshot(sessions: [
            session(first, title: secretTitle, project: "Memory", state: .active),
            session(second, title: "Haftalık rapor betiği", project: "Raporlar", state: .waiting, origin: .terminal),
            session(third, title: nil, project: nil, state: .unknown, verified: false),
        ], shared: [], detached: [])
        let sample = sample(apps, background: node + python + system, extra: first + second + third)
        let infos: [pid_t: ProcessIdentityInfo] = [
            500: info(.node, .devServer, "Web geliştirme sunucusu", project: "Vitrin", launcher: "Terminal",
                      ports: [5173]),
            501: info(.node, .build, "Derleme aracı", project: "Vitrin"),
            202: info(.node, .mcpServer, "Araç sunucusu"),
            203: info(.python, .script, "Python betiği"),
            800: info(.systemService, .system, "macOS tercih hizmeti"),
        ]
        let ranked = [
            ranked(safari[0], .review, "Uzun süredir arka planda; açık sekmeleriniz olabilir.",
                   members: [safari[1]], app: apps[1].identity),
            ranked(node[0], .review, "Bir süredir iş yapmıyor görünüyor.", members: [node[1]]),
            ranked(python[0], .safe, "Arka planda ve sakin."),
            ranked(preview[0], .safe, "Uzun süredir kullanılmadı.", app: apps[2].identity),
        ]
        return Scene(sample: sample, sessions: sessions, ranked: ranked, infos: infos)
    }
}
