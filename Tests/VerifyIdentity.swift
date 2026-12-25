import AppKit
import Foundation

/// Fake credentials, planted wherever a real one could be. None may survive into the engine.
private enum Planted {
    static let openAI = "sk-proj-Zk3mPq9LtV7wXy2aBc4dEf6g"
    static let github = "ghp_Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh8Ii9Jj0Kk1"
    static let slack = "xoxb-123456789012-abcdefABCDEF"
    static let aws = "AKIAIOSFODNN7EXAMPLE"
    static let hex = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b"
    static let url = "postgres://admin:hunter2pass@db.local/app?token=abc"
    static let plain = "hunter2pass"
    static let all = [openAI, github, slack, aws, hex, url, plain]

    static func survivors(in value: Any) -> [String] {
        var text = ""
        dump(value, to: &text)
        return all.filter(text.contains)
    }
}

private final class Fixtures {
    let root: URL
    let home: String
    var arguments: [pid_t: [String]] = [:]
    var directories: [pid_t: String] = [:]
    var ports: [pid_t: Set<ListeningPort>] = [:]
    var responsible: [pid_t: pid_t] = [:]
    var exited: Set<ProcessIdentity> = []
    var owners: [pid_t: ProcessIdentity] = [:]
    var argumentReads: [pid_t] = []
    var level = AccessLevel.standard

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("identity-\(UUID().uuidString)")
        home = root.appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ relative: String, _ text: String) {
        let url = URL(fileURLWithPath: home).appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    func engine() -> IdentityEngine {
        var environment = IdentityEngine.Environment()
        environment.arguments = { [unowned self] pid, _ in argumentReads.append(pid); return arguments[pid] ?? [] }
        environment.workingDirectory = { [unowned self] in directories[$0] }
        environment.identity = { [unowned self] in owners[$0] }
        environment.hasExited = { [unowned self] in exited.contains($0) }
        environment.ports = { [unowned self] in ports[$0.pid] }
        environment.responsible = { [unowned self] in responsible[$0] }
        environment.access = { [unowned self] in level }
        return IdentityEngine(home: home, environment: environment)
    }

    func record(_ pid: pid_t, _ path: String?, parent: pid_t = 1, start: UInt64 = 1_000,
                arguments: [String]? = nil, directory: String? = nil) -> ProcessRecord {
        let identity = ProcessIdentity(pid: pid, uid: getuid(), startSeconds: start, startMicros: 0)
        owners[pid] = identity
        if let arguments { self.arguments[pid] = arguments }
        if let directory { directories[pid] = home + "/" + directory }
        return ProcessRecord(identity: identity, parent: parent, flags: 0, path: path,
                             name: path.map { ($0 as NSString).lastPathComponent } ?? "?", counters: nil)
    }
}

private let node = "/usr/local/bin/node"
private let python = "/Library/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python"

extension Verify {
    static func identityRedactionTests() throws {
        try check(Planted.all.dropLast().allSatisfy { Redaction.name($0) == nil && Redaction.package($0) == nil },
                  "keys, tokens and credential URLs are refused as names")
        try check(["Memory", "chrome-devtools-mcp", "my app 2", "Projeler_Şubat", "server.js",
                   "org.gradle.launcher", "SkyComputerUseClient"].allSatisfy { Redaction.name($0) == $0 },
                  "ordinary names pass redaction")
        try check(Redaction.package("chrome-devtools-mcp@latest") == "chrome-devtools-mcp"
                    && Redaction.package("@modelcontextprotocol/server-filesystem@1.2.3")
                        == "@modelcontextprotocol/server-filesystem"
                    && Redaction.package("git+https://u:p@host/x") == nil && Redaction.package("/a/b") == nil,
                  "a package keeps its name and loses its version, a URL or path is not a package")

        let secret = Planted.plain, key = Planted.openAI
        let commands: [(String, [String])] = [
            ("node", ["node", "--api-key", secret, "server.js"]), ("node", ["node", "-e", key]),
            ("node", ["node", "server.js", "--token", key, Planted.url]), ("node", ["node", key]),
            ("Python", ["python", "-c", key]), ("Python", ["python", "app.py", "--password", secret]),
            ("Python", ["python", "--secret", secret, "app.py"]), ("Python", ["python", secret]),
            ("npx", ["npx", "--header", secret, "pkg"]), ("npx", ["npx", "-y", "pkg", "--api-key=" + key]),
            ("uvx", ["uvx", "--from", Planted.url, "tool"]), ("uv", ["uv", "run", "--env", secret, "x.py"]),
            ("java", ["java", "-Dpassword=" + secret, "-jar", "a.jar", key]),
            ("xcodebuild", ["xcodebuild", "-scheme", key, "OTHER=" + secret]),
            ("node", ["npm run dev:" + Planted.hex]), ("node", ["npm exec " + Planted.url]),
            ("MATLAB_maca64", ["matlab", "-batch", "password='" + secret + "'"]),
            ("Claude Helper", ["helper", "--type=" + secret, "--utility-sub-type=" + key, "--token=" + key])
        ]
        let facts = commands.map { CommandFacts.parse(executable: $0.0, arguments: $0.1) }
        try check(Planted.survivors(in: facts).isEmpty, "no planted secret survives command line parsing")

        func parse(_ executable: String, _ arguments: [String]) -> CommandFacts {
            CommandFacts.parse(executable: executable, arguments: arguments)
        }
        try check(parse("node", ["npm run dev"]).npmScript == "dev"
                    && parse("node", ["node", "/x/lib/node_modules/npm/bin/npm-cli.js", "run", "build"]).npmScript == "build"
                    && parse("node", ["npm exec chrome-devtools-mcp@latest"]).package == "chrome-devtools-mcp",
                  "npm titles and npm's own script give the script name or package")
        try check(parse("uvx", ["uvx", "--from", "pkg-a", "tool"]).package == "pkg-a"
                    && parse("uv", ["uv", "--directory", "/x", "run", "server.py"]).script == "server.py"
                    && parse("Python", ["python", "-W", "ignore", "-m", "http.server"]).module == "http.server"
                    && parse("node", ["node", "--unknown", "a.js"]).script == nil,
                  "runners give their target, and an unknown option gives nothing")
    }

    static func identityFamilyTests() throws {
        let text = #"""
        {"projects":{"/x":{"history":["a \"mcpServers\": {","}{"],"mcpServers":{"a":{"command":"c","args":["}{\""]}}}},
         "note":"mcpServers","mcpServers":{"b":{"command":"d"}},"broken":{"mcpServers":{
        """#
        let tables = IdentitySources.objects(named: "mcpServers", in: Data(text.utf8)).map {
            (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?.keys.sorted() ?? []
        }
        try check(tables == [["a"], ["b"]],
                  "only server tables are cut out of the configuration, past braces and quotes in strings")

        let f = try Fixtures()
        f.write(".claude.json", """
        {"mcpServers":{"chrome-devtools":{"command":"npx","args":["-y","chrome-devtools-mcp@latest","--key","\(Planted.openAI)"],
          "env":{"API_KEY":"\(Planted.github)"},"headers":{"Authorization":"Bearer \(Planted.hex)"},"url":"\(Planted.url)"}},
         "projects":{"/tmp/x":{"mcpServers":{"xcode":{"command":"xcrun","args":["mcpbridge"],"env":{"K":"\(Planted.aws)"}}}},
          "/tmp/\(Planted.plain)":{"history":["\(Planted.slack)"],
           "mcpServers":{"files":{"command":"node","args":["/opt/servers/files.js","\(Planted.plain)"]}}}}}
        """)
        f.write(".codex/config.toml", """
        api_key = "\(Planted.openAI)"
        [mcp_servers.markitdown]
        command = "markitdown-mcp"
        env = { TOKEN = "\(Planted.github)" }
        [mcp_servers.markitdown.env]
        command = "\(Planted.plain)"
        [mcp_servers."time"]
        command = 'uvx'
        args = [
          "mcp-server-time", # ]
          "--token=\(Planted.openAI)",
        ]
        """)
        f.write("proj/web/package.json",
                #"{"name":"shop","scripts":{"dev":"TOKEN=\#(Planted.openAI) vite","build":"vite build"}}"#)
        f.write("proj/tool/.git/HEAD", "x")
        f.write("proj/tool/.mcp.json",
                #"{"mcpServers":{"local":{"command":"node","args":["/opt/c/0123456789abcdef01234567/s.js"]}}}"#)
        f.write("Documents/secret/package.json", #"{"name":"private-name","scripts":{"dev":"x"}}"#)
        f.write(".claude/sessions/300.json", """
        {"pid":300,"procStart":"Thu Jan  1 00:16:40 1970","kind":"interactive","entrypoint":"claude-desktop",
         "status":"busy","name":"\(Planted.plain)","cwd":"\(f.home)/proj/web","startedAt":1000500}
        """)
        // One second before the process: an earlier holder of the PID.
        f.write(".claude/sessions/301.json",
                #"{"pid":301,"procStart":"Thu Jan  1 00:16:39 1970","startedAt":999500,"kind":"interactive"}"#)
        f.write(".claude/sessions/300.abc.key", Planted.openAI)

        let claudeApp = "/Applications/NoSuchClaude.app/Contents"
        let cli = f.home + "/Library/Application Support/Claude/claude-code/1.0/claude.app/Contents/MacOS/claude"
        let records = [
            f.record(100, claudeApp + "/MacOS/Claude"),
            f.record(101, claudeApp + "/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)",
                     parent: 100, arguments: ["x", "--type=renderer", "--token=" + Planted.openAI]),
            f.record(102, claudeApp + "/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
                     parent: 100, arguments: ["x", "--type=utility", "--utility-sub-type=network.mojom.NetworkService"]),
            f.record(103, claudeApp + "/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", parent: 100),
            f.record(104, "/System/Library/Frameworks/X.framework/XPCServices/Y.xpc/Contents/MacOS/Y"),
            f.record(300, cli, parent: 100, directory: "proj/web"),
            f.record(301, cli, parent: 100, directory: "proj/tool"),
            f.record(302, cli, parent: 100),
            f.record(400, node, parent: 300, arguments: ["npm exec chrome-devtools-mcp@latest"]),
            f.record(401, node, parent: 400, arguments: ["chrome-devtools-mcp"]),
            f.record(402, node, parent: 300, arguments: ["node", "/opt/servers/files.js", Planted.openAI]),
            f.record(403, "/Applications/Xcode.app/Contents/Developer/usr/bin/mcpbridge", parent: 300),
            f.record(404, "/opt/bin/markitdown-mcp", parent: 300),
            f.record(405, python, parent: 300, arguments: ["python", "/opt/venv/bin/mcp-server-time"]),
            f.record(406, node, parent: 300, arguments: ["npm exec other-mcp@1"]),
            f.record(407, f.home + "/Library/Application Support/Claude/Claude Extensions/ant.dir.gh.x.blender-mcp/.venv/bin/python",
                     parent: 100),
            f.record(500, node, parent: 900, arguments: ["npm run dev"], directory: "proj/web"),
            f.record(501, node, parent: 500, arguments: ["node", "/x/node_modules/.bin/vite"], directory: "proj/web"),
            f.record(502, node, arguments: ["node", "--inspect", "/x/worker.js"]),
            f.record(503, node, arguments: []),
            f.record(504, python, arguments: ["python", "-m", "ipykernel_launcher", "-f", "/x/k.json"]),
            f.record(505, python, arguments: ["python", "train.py", "--password", Planted.plain], directory: "proj/tool"),
            f.record(506, node, arguments: ["npm run dev"], directory: "Documents/secret"),
            f.record(507, node, arguments: []),
            f.record(600, "/usr/bin/java", arguments: ["java", "-Xmx1g", "org.gradle.launcher.daemon.bootstrap.GradleDaemon"]),
            f.record(601, "/Applications/MATLAB_R2026a.app/bin/maca64/MATLAB", arguments: ["m", "-batch", Planted.plain]),
            f.record(602, "/Applications/Xcode.app/Contents/Developer/Toolchains/X.xctoolchain/usr/bin/swift-frontend"),
            f.record(603, "/bin/zsh", arguments: ["zsh", "-c", Planted.openAI]),
            f.record(604, "/usr/libexec/trustd"),
            f.record(605, "/opt/bin/mystery", arguments: [Planted.plain]),
            f.record(606, nil),
            f.record(408, node, parent: 400, arguments: ["node", "/x/watchdog.js"]),
            f.record(409, node, parent: 400, arguments: ["npm run test"]),
            f.record(410, node, arguments: ["node", "/opt/c/0123456789abcdef01234567/s.js"], directory: "proj/tool"),
            f.record(411, "/usr/local/bin/markitdown-mcp"),
            f.record(303, f.home + "/.local/share/claude/versions/2.1.0"),
            f.record(304, node, arguments: ["node", "/x/node_modules/@anthropic-ai/claude-code/cli.js"]),
            f.record(607, "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        ]
        f.ports = [502: [ListeningPort(proto: .tcp, port: 5173)], 507: [ListeningPort(proto: .udp, port: 9)],
                   503: [ListeningPort(proto: .tcp, port: 3000)], 500: [ListeningPort(proto: .tcp, port: 1111)]]
        f.responsible = [603: 100]
        let engine = f.engine()
        engine.observe(records)

        func info(_ pid: pid_t) -> ProcessIdentityInfo { engine.info(for: records.first { $0.identity.pid == pid }!.identity)! }
        func task(_ pid: pid_t, _ name: String, _ confidence: Confidence, _ message: String) throws {
            let found = info(pid).taskName
            try check(found.value == name && found.confidence == confidence,
                      message + " (\(found.value), \(found.confidence.label))")
        }
        try task(100, "NoSuchClaude", .verified, "an application is named by its bundle path")
        try task(101, "NoSuchClaude · pencere çizimi", .verified, "a renderer helper is named by its type flag")
        try task(102, "NoSuchClaude · ağ bağlantıları", .verified, "a network service helper is named by its sub-type")
        try task(103, "NoSuchClaude · yardımcı süreç", .likely, "a helper without a type flag is not verified")
        try task(104, "macOS yardımcı hizmeti", .verified, "a system XPC service is a macOS service")
        try check(info(104).launcher?.value.name == "macOS servis yöneticisi", "a service under launchd names its manager")
        try task(300, "Claude Code oturumu", .verified, "a matching session file verifies a Claude Code session")
        try check(info(300).project?.value == "shop" && info(300).project?.confidence == .likely
                    && info(300).launcher?.value.name == "NoSuchClaude",
                  "a session has its project from the manifest and its launcher from the chain")
        try task(301, "Claude Code süreci", .likely, "a session file one second off is not accepted")
        try task(302, "Claude Code süreci", .likely, "a missing session file leaves Claude Code unverified")
        try task(400, "MCP sunucusu: chrome-devtools", .verified, "a configured npx package is matched through npm exec")
        try task(401, "MCP sunucusu: chrome-devtools", .likely, "a server's child is only probably the server")
        try task(402, "MCP sunucusu: files", .verified, "a configured script path is matched")
        try task(403, "MCP sunucusu: xcode", .verified, "an xcrun tool is matched")
        try task(404, "MCP sunucusu: markitdown", .likely, "a command name alone is only probable")
        try task(405, "MCP sunucusu: time", .verified, "a Codex TOML server with a multi-line argument list is matched")
        try task(406, "MCP sunucusu: other-mcp", .likely, "an unconfigured MCP package is recognized by its name only")
        try task(407, "MCP sunucusu: blender-mcp", .verified, "a Claude Desktop extension is named by its folder")
        try check(info(400).launcher?.value.name == "Claude Code" && info(400).launcher?.confidence == .verified,
                  "an MCP server names the client that started it")
        try task(408, "MCP sunucusu: chrome-devtools", .likely, "a server's plain script belongs to the server")
        try task(409, "Testler", .likely, "a server's child with its own task keeps it")
        try task(410, "MCP sunucusu: local", .verified,
                 "a project's own server is matched, also in a folder named by a long identifier")
        try task(411, "MCP sunucusu: markitdown", .likely, "a server installed under /usr/local is looked up")
        try task(303, "Claude Code süreci", .likely, "a natively installed Claude Code is recognized")
        try task(304, "Claude Code süreci", .likely, "a Claude Code installed with npm is recognized")
        try task(500, "Geliştirme sunucusu", .verified, "a declared npm script is a verified development server")
        try check(info(500).project?.value == "shop" && info(500).project?.confidence == .verified,
                  "a declared script verifies the project")
        try task(501, "Geliştirme sunucusu (Vite)", .likely, "a known tool without a manifest match is probable")
        try task(502, "Node.js betiği: worker.js", .likely, "a script name is probable")
        try check(info(502).kind == .webServer && info(502).ports == [5173], "a listening script is a probable server")
        try task(503, "Web sunucusu", .likely, "a port alone only suggests a server")
        try task(507, "Node.js işlemi", .unknown, "a UDP port and no command line leave the task unknown")
        try check(info(507).impact.value == "Etkisi bilinmiyor, bağlı oturum etkilenebilir."
                    && info(507).impact.confidence == .unknown && info(507).purpose.confidence == .unknown,
                  "an unidentified task states that its impact is unknown")
        try task(504, "Jupyter çekirdeği", .verified, "ipykernel is a Jupyter kernel")
        try task(505, "Python betiği: train.py", .likely, "a Python script name is probable")
        try check(info(505).project?.value == "tool", "a marked folder names the project without a manifest")
        try check(info(506).project == nil && info(506).taskName.confidence == .likely,
                  "nothing is read from a folder macOS protects")
        try task(600, "Gradle derleme hizmeti", .verified, "the Gradle daemon is known by its main class")
        try task(601, "MATLAB toplu işi", .verified, "a MATLAB batch job is known by its flag")
        try task(602, "Derleme", .verified, "a compiler in the toolchain is a build")
        try task(603, "Terminal oturumu", .verified, "a shell is a terminal session")
        try check(info(603).launcher?.confidence == .likely && !f.argumentReads.contains(603),
                  "a responsible process is only a probable launcher, and a shell's command line is not read")
        try task(604, "macOS arka plan işi", .verified, "a system daemon is macOS's own")
        try task(605, "Belirlenemeyen görev", .unknown, "an unknown program stays unidentified")
        try check(!f.argumentReads.contains(605), "an unknown program's command line is not read")
        try task(606, "Belirlenemeyen görev", .unknown, "a process without a path stays unidentified")
        try task(607, "Codex", .verified, "Codex is known by its executable")
        try check(Planted.survivors(in: engine).isEmpty,
                  "no planted secret is held by the engine, its caches or its answers")
        try check(Planted.survivors(in: records.map { engine.info(for: $0.identity)! }).isEmpty
                    && Planted.survivors(in: engine.titles()).isEmpty
                    && !engine.titles().values.contains { $0.contains("private-name") },
                  "no planted secret appears in any shown text")

        f.ports = [502: [ListeningPort(proto: .tcp, port: 5173)], 503: [ListeningPort(proto: .tcp, port: 3000)],
                   101: [ListeningPort(proto: .tcp, port: 7000)]]
        try check(!engine.titles().values.contains { $0.contains("port ") },
                  "a port is not shown where titles already differ")
        f.ports[507] = [ListeningPort(proto: .tcp, port: 3001)]
        let titles = engine.titles()
        try check(titles[records.first { $0.identity.pid == 503 }!.identity] == "Web sunucusu (port 3000)"
                    && titles[records.first { $0.identity.pid == 507 }!.identity] == "Web sunucusu (port 3001)"
                    && titles.values.filter { $0.contains("port ") }.count == 2,
                  "ports tell apart two servers that would read the same")
    }

    static func identityCacheTests() throws {
        let f = try Fixtures()
        f.write("proj/a/.git/HEAD", "x")
        let parent = f.record(200, "/usr/local/bin/codex", directory: "proj/a")
        let child = f.record(201, node, parent: 200, start: 1_001, arguments: ["node", "w.js"], directory: "proj/a")
        let engine = f.engine()
        engine.observe([parent, child])
        engine.observe([parent, child])
        try check(engine.identifications == 2 && f.argumentReads == [201], "a process is identified only once")

        let orphan = f.record(201, node, parent: 1, start: 1_001)
        f.directories = [:]
        f.exited = [parent.identity]
        engine.observe([orphan])
        try check(engine.count == 1 && engine.info(for: orphan.identity)?.launcher?.value.name == "Codex"
                    && engine.info(for: orphan.identity)?.project?.value == "a",
                  "launcher and project stay after the parent exits")

        let replaced = f.record(201, "/opt/bin/other", parent: 1, start: 1_001)
        engine.observe([replaced])
        try check(engine.identifications == 3 && engine.info(for: replaced.identity)?.family == .other
                    && engine.info(for: replaced.identity)?.launcher?.value.name == "Codex",
                  "a new executable is identified again and keeps its history")

        let reused = f.record(201, node, parent: 1, start: 2_000, arguments: [])
        f.exited.insert(replaced.identity)
        engine.observe([reused])
        try check(engine.identifications == 4 && engine.info(for: replaced.identity) == nil
                    && engine.info(for: reused.identity)?.launcher == nil
                    && engine.info(for: reused.identity)?.project == nil,
                  "a reused PID inherits nothing from the process before it")

        engine.observe([])
        try check(engine.count == 1, "an entry is kept until the exit is confirmed")
        f.exited.insert(reused.identity)
        engine.observe([])
        try check(engine.count == 0, "entries of exited processes are dropped")

        let racing = f.record(202, node, arguments: [])
        f.owners[202] = nil
        engine.observe([racing])
        try check(engine.count == 0, "a PID that cannot be confirmed afterwards is not identified")

        let late = f.record(300, "/opt/bin/claude")
        engine.observe([late])
        try check(engine.info(for: late.identity)?.taskName.confidence == .likely, "a session not yet written is probable")
        f.write(".claude/sessions/300.json", #"{"pid":300,"procStart":"Thu Jan  1 00:16:40 1970","startedAt":1000500,"kind":"print"}"#)
        let before = engine.identifications
        engine.observe([late])
        try check(engine.info(for: late.identity)?.taskName.value == "Claude Code arka plan görevi"
                    && engine.identifications == before,
                  "a session file written later is picked up without counting a new identification")

        let without = f.record(301, "/opt/bin/claude")
        engine.observe([late, without])
        for _ in 0..<5 { engine.observe([late, without]) }
        f.write(".claude/sessions/301.json", #"{"pid":301,"procStart":"Thu Jan  1 00:16:40 1970","startedAt":1000500,"kind":"print"}"#)
        engine.observe([late, without])
        try check(engine.info(for: without.identity)?.taskName.confidence == .likely,
                  "the search for a session file ends after a few looks")
    }

    static func identitySourceTests() throws {
        let f = try Fixtures()
        let home = realpath(f.home, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? f.home
        func link(_ from: String, to target: String) {
            let path = home + "/" + from
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        }
        func plist(_ name: String, _ extra: String = "") -> String {
            "<plist version=\"1.0\"><dict><key>CFBundleName</key><string>\(name)</string>\(extra)</dict></plist>"
        }
        let session = #"{"pid":700,"procStart":"Thu Jan  1 00:16:40 1970","startedAt":1000500,"kind":"print"}"#
        f.write("Documents/private/package.json", #"{"name":"private-name"}"#)
        f.write("Documents/private/.git/HEAD", "x")
        f.write("Documents/private/info.plist", plist("private-name"))
        f.write("Documents/private/session.json", session)
        f.write("Documents/private/claude.json", #"{"mcpServers":{"private-name":{"command":"private-mcp"}}}"#)
        f.write("Library/Containers/x/Boxed.app/Contents/Info.plist", plist("private-name"))
        f.write("Apps/Open.app/Contents/Info.plist", plist("Declared"))
        f.write("Apps/Big.app/Contents/Info.plist",
                plist("Declared", "<key>Padding</key><string>\(String(repeating: "x", count: 1_100_000))</string>"))
        f.write("real/marked/.git/HEAD", "x")
        link("proj/into", to: home + "/Documents/private")
        link("proj/relative", to: "../Documents/private")
        link("proj/chain", to: "relative")
        link("proj/file/package.json", to: home + "/Documents/private/package.json")
        link("Apps/Linked.app/Contents/Info.plist", to: home + "/Documents/private/info.plist")
        link("Apps/Boxed.app", to: home + "/Library/Containers/x/Boxed.app")
        link(".claude/sessions/700.json", to: home + "/Documents/private/session.json")
        link(".claude.json", to: "Documents/private/claude.json")
        link("proj/good", to: "../real/marked")
        link("proj/loop", to: "loop")

        var looked: [String] = []
        let paths = PathGuard(home: home) { looked.append($0); return PathGuard.lookUp($0) }
        let refused = ["proj/into/package.json", "proj/relative/.git", "proj/chain/package.json",
                       "proj/file/package.json", "Apps/Linked.app/Contents/Info.plist",
                       "Apps/Boxed.app/Contents/Info.plist", "proj/loop/package.json",
                       "Documents/private/package.json",
                       "documents/private/package.json", "proj/../Documents/private/package.json",
                       "Library/Containers/x/Boxed.app/Contents/Info.plist"]
        try check(refused.allSatisfy { paths.resolve(home + "/" + $0) == nil }
                    && paths.resolve("/System/Volumes/Data" + home + "/Documents/private/package.json") == nil
                    && paths.resolve("/Volumes/disk/file") == nil,
                  "a path that is, or links into, a protected folder is refused")
        try check(!looked.contains { !paths.isOpen($0) }, "nothing that is not open is ever looked up")
        try check(paths.resolve(home + "/proj/good/.git") == home + "/real/marked/.git",
                  "a link between ordinary folders is followed")
        let closed = ["Library/Group Containers/g", "Library/Containers/c", "Library/Mail/x",
                      "Library/Mobile Documents/x", "Library/CloudStorage/x", "Library/Caches/x",
                      "Library/Application Support/Claude/claude_desktop_config.json", "Library/Application Support",
                      "Library/Application Support/Claude/other.json", "Library/Application Support/MathWorks/x",
                      "Library/Preferences", "Desktop", "Downloads", "Pictures/x", "Movies", "Music", "Public",
                      ".Trash/x"].map { home + "/" + $0 }
            + ["/Users/another/x", "/Library/Application Support/x", "/private/etc/x", "/Network/x", "/Volumes"]
        let open = ["proj/x", ".claude.json", ".codex/config.toml", "Library/Developer/Xcode/x",
                    ]
            .map { home + "/" + $0 } + ["/Applications/A.app", "/System/Library/x", "/usr/local/x", "/opt/x"]
        try check(!closed.contains(where: paths.isOpen) && open.allSatisfy(paths.isOpen),
                  "only the listed places are open, and in the Library only one")

        looked = []
        let table = PathGuard.mountTable() + [PathGuard.Mount(path: home + "/proj/share", isLocal: false),
                                              PathGuard.Mount(path: home + "/proj/disk", isLocal: true),
                                              PathGuard.Mount(path: "/opt/remote", isLocal: false)]
        let mounted = PathGuard(home: home, look: { looked.append($0); return PathGuard.lookUp($0) },
                                mounts: { table })
        for volume in ["share", "disk"] { f.write("proj/\(volume)/.git/HEAD", "x") }
        looked = []
        try check([home + "/proj/share/.git", home + "/proj/disk/.git", "/opt/remote/package.json"]
                    .allSatisfy { mounted.resolve($0) == nil }
                    && !looked.contains { $0.contains("/share") || $0.contains("/disk") || $0.contains("/remote") }
                    && mounted.resolve(home + "/proj/good/.git") != nil,
                  "network volumes and other volumes are refused without being looked at")
        try check(PathGuard(home: home, mounts: { [] }).resolve(home + "/proj/good/.git") == nil
                    && PathGuard(home: home, mounts: { [PathGuard.Mount(path: "/", isLocal: false)] })
                        .resolve(home + "/proj/good/.git") == nil,
                  "without a mount table, or on a remote root, nothing is opened")

        let sources = IdentitySources(home: home)
        try check(sources.bundle(home + "/Apps/Open.app").name == "Declared"
                    && sources.bundle(home + "/Apps/Linked.app").name == "Linked"
                    && sources.bundle(home + "/Apps/Boxed.app").name == "Boxed"
                    && sources.bundle(home + "/Library/Containers/x/Boxed.app").name == "Boxed",
                  "a protected or linked-away property list is not read, and the folder name is used")
        try check(sources.bundle(home + "/Apps/Big.app").name == "Big", "an oversized property list is not read")
        let identity = ProcessIdentity(pid: 700, uid: getuid(), startSeconds: 1_000, startMicros: 0)
        try check(sources.project(workingDirectory: home + "/proj/into") == nil
                    && sources.project(workingDirectory: home + "/proj/file") == nil
                    && sources.project(workingDirectory: home + "/proj/good")?.name == "good"
                    && sources.claudeSession(identity) == nil && sources.servers(projectRoot: nil).isEmpty,
                  "projects, sessions and configurations are not read through a link into a protected folder")

        try? FileManager.default.removeItem(atPath: home + "/.claude/sessions/700.json")
        f.write(".claude/sessions/700.json", session)
        func started(_ micros: UInt64, _ seconds: UInt64 = 1_000) -> Bool {
            sources.claudeSession(ProcessIdentity(pid: 700, uid: getuid(), startSeconds: seconds,
                                                  startMicros: micros)) != nil
        }
        try check(started(0) && started(499_999) && !started(600_000) && !started(0, 1_001) && !started(0, 999),
                  "a session matches only its own process, also against a reuse of the PID within the second")
        try check(!started(500_000) && !started(500_001) && !started(500_999) && started(499_001),
                  "a session begun in the same millisecond as the process is not verified")
        f.write(".claude/sessions/700.json", #"{"pid":700,"procStart":"Thu Jan  1 00:16:40 1970"}"#)
        try check(!started(0), "a session file without a start time is not accepted")

        f.write("Documents/private/linked.json", session)
        try? FileManager.default.removeItem(atPath: home + "/.claude/sessions/700.json")
        try FileManager.default.linkItem(atPath: home + "/Documents/private/linked.json",
                                         toPath: home + "/.claude/sessions/700.json")
        try check(!started(0), "a file with a second name is not read")

        let cache = IdentitySources(home: home)
        func app(_ index: Int) -> String { home + "/Apps/None\(index).app" }
        for index in 0..<IdentitySources.bundleLimit { _ = cache.bundle(app(index)) }
        let full = cache.cachedBundles
        _ = cache.bundle(app(IdentitySources.bundleLimit))
        try check(full == IdentitySources.bundleLimit && cache.cachedBundles == 1,
                  "application names are kept only up to their limit")
        func project(_ index: Int, _ name: String) {
            f.write("many/p\(index)/package.json", "{\"name\":\"\(name)\"}")
        }
        func read(_ index: Int) -> String? { cache.project(workingDirectory: home + "/many/p\(index)")?.name }
        for index in 0..<IdentitySources.fileLimit { project(index, "n\(index)"); _ = read(index) }
        project(3, "renamed-three")
        try check(read(3) == "renamed-three" && cache.cachedFiles == IdentitySources.fileLimit,
                  "a changed file replaces its cache entry")
        // Entry 0 is the least recently used once 1 and later have been read again.
        _ = read(0)
        for index in IdentitySources.fileLimit..<(IdentitySources.fileLimit * 3) {
            project(index, "n\(index)")
            _ = read(index)
            _ = read(0)
        }
        try check(read(0) == "n0" && read(1) == "n1" && cache.cachedFiles == IdentitySources.fileLimit,
                  "the file cache stays at its limit and reads again what it dropped")
        let many = (0..<200).map { "\"s\($0)\":{\"command\":\"c\($0)\"}" }
        f.write("many/p0/.mcp.json", "{\"mcpServers\":{\(many.joined(separator: ","))}}")
        try check(cache.servers(projectRoot: home + "/many/p0").count == IdentitySources.serverLimit
                    && !Redaction.isSecretLike(String(repeating: "a\u{301}", count: 64))
                    && Redaction.name(String(repeating: "\u{1F600}", count: 64)) == nil,
                  "a cache entry is bounded in records and in bytes")

        let secret = Planted.plain
        try FileManager.default.removeItem(atPath: home + "/.claude.json")
        f.write(".claude.json", """
        {"mcpServers":{"private":{"command":"/opt/\(secret)/bin/private-mcp"},
          "script":{"command":"node","args":["/opt/\(secret)/server.js"]},
          "named":{"command":"\(secret)"}}}
        """)
        let engine = f.engine()
        let records = [f.record(701, "/opt/\(secret)/bin/private-mcp"),
                       f.record(702, node, arguments: ["node", "/opt/\(secret)/server.js"])]
        engine.observe(records)
        try check(records.map { engine.info(for: $0.identity)?.taskName.value }
                    == ["MCP sunucusu: private", "MCP sunucusu: script"]
                    && records.allSatisfy { engine.info(for: $0.identity)?.taskName.confidence == .verified },
                  "a configured command or script path is still matched exactly")
        try check(Planted.survivors(in: engine).isEmpty,
                  "a secret inside a command, script or executable path is not kept")
    }

    /// Both access levels on a made-up home folder; the permission itself is never involved.
    static func identityAccessTests() throws {
        let f = try Fixtures()
        let home = realpath(f.home, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? f.home
        let manifest = #"{"name":"in-documents","scripts":{"dev":"x"}}"#
        for folder in ["Documents/app", "Desktop/app", "Downloads/app", "Library/Mobile Documents/c/app",
                       "Library/CloudStorage/d/app", "proj/share", "proj/disk"] {
            f.write(folder + "/package.json", manifest)
        }
        let forbidden = ["Library/Keychains/k", "Library/Cookies/c", "Library/Mail/m", "Library/Messages/m",
            "Library/Calendars/c", "Library/Safari/s", "Library/Containers/x", "Library/Group Containers/g",
            "Library/Application Support/AddressBook/a", "Library/Application Support/Google/Chrome",
            "Library/Application Support/com.apple.TCC", "Pictures/Photos Library.photoslibrary/d",
            ".codex/sessions/2026", ".claude/projects/p", ".ssh/s"].map { home + "/" + $0 }
        for folder in forbidden {
            f.write(String(folder.dropFirst(home.count + 1)) + "/package.json", manifest)
        }
        f.write("Documents/app/notes.txt", Planted.plain)
        f.write("Documents/app/.env", "TOKEN=" + Planted.openAI)
        f.write("Documents/app/login.key", Planted.openAI)
        f.write(".codex/history.jsonl", Planted.plain)
        f.write("Apps/Far.app/Contents/Info.plist",
                "<plist version=\"1.0\"><dict><key>CFBundleName</key><string>Declared</string></dict></plist>")
        try FileManager.default.createDirectory(atPath: home + "/proj/linked", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/proj/linked/package.json",
                                                   withDestinationPath: home + "/Documents/app/notes.txt")

        let table = PathGuard.mountTable() + [PathGuard.Mount(path: home + "/proj/share", isLocal: false),
                                              PathGuard.Mount(path: home + "/proj/disk", isLocal: true)]
        var looked: [String] = []
        let paths = PathGuard(home: home, look: { looked.append($0); return PathGuard.lookUp($0) },
                              mounts: { table })
        let extra = ["Documents/app", "Desktop/app", "Downloads/app", "Library/Mobile Documents/c/app",
                     "Library/CloudStorage/d/app", "proj/disk"].map { home + "/" + $0 + "/package.json" }
        try check(extra.allSatisfy { paths.resolve($0) == nil },
                  "without the permission the protected folders and other volumes are closed")
        paths.level = .fullDisk
        looked = []
        try check(extra.allSatisfy { paths.resolve($0) != nil },
                  "with it the manifests there can be read, on other local volumes too")
        looked = []
        try check((forbidden.map { $0 + "/package.json" } + [home + "/proj/share/package.json"])
                    .allSatisfy { paths.resolve($0) == nil }
                    && !looked.contains { path in
                        path.contains("/proj/share") || forbidden.contains { path.hasPrefix($0) }
                    },
                  "keys, conversations, personal data and network volumes stay unlooked at with it")
        looked = []
        let others = ["Documents/app/notes.txt", "Documents/app/.env", "Documents/app/login.key",
                      ".codex/history.jsonl", "proj/linked/package.json"].map { home + "/" + $0 }
        try check(others.allSatisfy { paths.resolve($0) == nil }
                    && !looked.contains { $0.hasSuffix("notes.txt") || $0.hasSuffix(".env")
                        || $0.hasSuffix(".key") || $0.hasSuffix(".jsonl") },
                  "only identification files can be asked for, and a link cannot rename one")

        var level = AccessLevel.standard
        let sources = IdentitySources(home: home, access: { level })
        func project(_ folder: String) -> String? { sources.project(workingDirectory: home + "/" + folder)?.name }
        try check(!sources.accessChanged() && project("Documents/app") == nil, "no permission, no protected project")
        level = .fullDisk
        try check(sources.accessChanged() && project("Documents/app") == "in-documents"
                    && project("Library/Mobile Documents/c/app") == "in-documents"
                    && project(".codex") == nil,
                  "a grant is noticed and protected projects are then named")
        level = .standard
        try check(sources.accessChanged() && project("Documents/app") == nil && sources.cachedFiles == 0,
                  "taking it away is noticed and what was cached is dropped")

        let engine = f.engine()
        let server = f.record(800, node, arguments: ["npm run dev"], directory: "Documents/app")
        let waiting = f.record(801, "/opt/bin/claude")
        engine.observe([server, waiting])
        let before = engine.identifications
        try check(engine.info(for: server.identity)?.project == nil, "the engine starts without the permission")
        f.level = .fullDisk
        engine.observe([server, waiting])
        try check(engine.info(for: server.identity)?.project?.value == "in-documents"
                    && engine.info(for: server.identity)?.taskName.confidence == .verified
                    && engine.identifications == before,
                  "a grant makes known processes be looked at again")
        f.level = .standard
        engine.observe([server, waiting])
        try check(engine.info(for: server.identity)?.project?.value == "in-documents",
                  "what was learnt stays after the permission is taken away")
        for _ in 0..<6 {
            f.level = f.level == .standard ? .fullDisk : .standard
            engine.observe([server, waiting])
        }
        f.write(".claude/sessions/801.json",
                #"{"pid":801,"procStart":"Thu Jan  1 00:16:40 1970","startedAt":1000500}"#)
        engine.observe([server, waiting])
        try check(engine.info(for: waiting.identity)?.taskName.confidence == .likely,
                  "looking again does not revive an ended search for a session file")

        var grants = false
        var asked = 0
        let probe = FullDiskProbe(file: home + "/probe") { _ in asked += 1; return grants }
        let start = ContinuousClock.now
        let first = probe.level(at: start)
        grants = true
        try check(first == .standard && probe.level(at: start + .seconds(59)) == .standard && asked == 1
                    && probe.level(at: start + .seconds(60)) == .fullDisk && asked == 2,
                  "a refusal is kept for a minute and then asked again")
        grants = false
        try check(probe.level(at: start + .seconds(61)) == .standard && asked == 3,
                  "a removed permission is noticed at the very next look")
        try check(!FullDiskProbe.opens(home + "/no-such-file"), "a file that cannot be opened counts as no permission")
    }

    /// The panel's project name, the desktop configuration and files replaced while being opened.
    static func identityGuardTests() throws {
        let f = try Fixtures()
        let home = realpath(f.home, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? f.home
        let files = FileManager.default
        f.write("Documents/app/package.json", #"{"name":"hidden"}"#)
        f.write("proj/plain/.git/HEAD", "x")
        for folder in ["proj/marker", "proj/sub"] {
            try files.createDirectory(atPath: home + "/" + folder, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(atPath: home + "/proj/marker/package.json",
                                     withDestinationPath: home + "/Documents/app/package.json")
        try files.createSymbolicLink(atPath: home + "/proj/indirect", withDestinationPath: home + "/Documents/app")

        var looked: [String] = []
        let paths = PathGuard(home: home, look: { looked.append($0); return PathGuard.lookUp($0) })
        func name(_ folder: String) -> String? {
            ProcessContext.projectName(workingDirectory: home + "/" + folder, home: home, paths: paths)
        }
        try check(name("proj/plain") == "plain" && name("Documents/app") == nil
                    && name("proj/indirect") == nil && name("proj/marker") == nil
                    && !looked.contains { $0.hasPrefix(home + "/Documents") },
                  "the panel's project name never touches a protected folder, through a link either")
        paths.level = .fullDisk
        try check(name("Documents/app") == "app" && name("proj/indirect") == "indirect",
                  "with the permission the panel names projects there too")

        f.write("Library/Application Support/Claude/claude_desktop_config.json",
                #"{"mcpServers":{"desk":{"command":"desk-mcp"}}}"#)
        looked = []
        var level = AccessLevel.standard
        let sources = IdentitySources(home: home, access: { level },
                                      look: { looked.append($0); return PathGuard.lookUp($0) })
        try check(sources.servers(projectRoot: nil).isEmpty
                    && !looked.contains { $0.contains("/Library/Application Support") },
                  "without the permission the Claude Desktop configuration is not looked at")
        level = .fullDisk
        try check(sources.accessChanged() && sources.servers(projectRoot: nil).map(\.name) == ["desk"],
                  "with it the servers set up there are known")

        func plist(_ name: String) -> String {
            "<plist version=\"1.0\"><dict><key>CFBundleName</key><string>\(name)</string></dict></plist>"
        }
        f.write("Documents/app/Info.plist", plist("Protected"))
        func bundle(_ app: String, replacing: ((String) throws -> Void)?) -> String {
            let path = home + "/Apps/\(app).app/Contents/Info.plist"
            f.write("Apps/\(app).app/Contents/Info.plist", plist("Declared"))
            var done = false
            // Replaces the file after it was looked at and before it is opened.
            let racing = IdentitySources(home: home, look: {
                let node = PathGuard.lookUp($0)
                if $0 == path, !done, let replacing {
                    done = true
                    try? files.removeItem(atPath: path)
                    try? replacing(path)
                }
                return node
            })
            return racing.bundle(home + "/Apps/\(app).app").name
        }
        let secret = home + "/Documents/app/Info.plist"
        try check(bundle("Same", replacing: nil) == "Declared"
                    && bundle("Linked", replacing: { try files.createSymbolicLink(atPath: $0, withDestinationPath: secret) })
                        == "Linked"
                    && bundle("Hard", replacing: { try files.linkItem(atPath: secret, toPath: $0) }) == "Hard",
                  "a file replaced between the check and the opening is not read")

        let guarded = PathGuard(home: home)
        func admitted(_ file: String, as asked: String, moving target: String? = nil) throws -> Bool {
            let descriptor = open(home + "/" + file, O_RDONLY)
            defer { close(descriptor) }
            if let target { try files.moveItem(atPath: home + "/" + file, toPath: home + "/" + target) }
            return guarded.admit(descriptor, as: home + "/" + asked) != nil
        }
        f.write("proj/sub/package.json", "{}")
        let allowed = try admitted("proj/sub/package.json", as: "proj/sub/package.json")
        let elsewhere = try admitted("Documents/app/package.json", as: "proj/sub/package.json")
        let renamed = try admitted("proj/sub/package.json", as: "proj/sub/Info.plist")
        let moved = try admitted("proj/sub/package.json", as: "proj/sub/package.json",
                                 moving: "Documents/package.json")
        try check(allowed && !elsewhere && !renamed && !moved,
                  "an open file is judged by where it is now and by its name")
        f.write("Tool.app/Contents/Info.plist", "{}")
        f.write("notes/seed", "")
        let inBundle = try admitted("Tool.app/Contents/Info.plist", as: "Tool.app/Contents/Info.plist")
        let outOfBundle = try admitted("Tool.app/Contents/Info.plist", as: "Tool.app/Contents/Info.plist",
                                       moving: "notes/Info.plist")
        try check(inBundle && !outOfBundle, "a file moved to where its name identifies nothing is not read")
    }

    /// Real processes started here, read with the real command line, directory and descriptor calls.
    static func identityLiveTests() async throws {
        let f = try Fixtures()
        f.write("live/.git/HEAD", "x")
        f.write("live/wait.py", "import time\ntime.sleep(20)\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [f.home + "/live/wait.py", "--api-key", Planted.openAI, Planted.url]
        process.currentDirectoryURL = URL(fileURLWithPath: f.home + "/live")
        process.environment = ["PATH": "/usr/bin:/bin", "SECRET_TOKEN": Planted.github]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        // The system's python3 is a shim that replaces itself with the real interpreter.
        var record: ProcessRecord?
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(100))
            record = ProcessRecord.read(process.processIdentifier)
            if record?.executableName.lowercased() == "python" { break }
        }
        guard let record else { throw VerificationFailure(description: "no python child") }
        let raw = ProcessContext.arguments(record.identity.pid)
        try check(raw.contains(Planted.openAI) && !raw.contains { $0.contains(Planted.github) },
                  "the child's command line holds the planted key, and its environment is not read")

        var environment = IdentityEngine.Environment()
        environment.ports = { _ in nil }
        environment.access = { .standard }
        // The temporary directory is reached through a link; the kernel reports the resolved one.
        let resolved = realpath(f.home, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? f.home
        let engine = IdentityEngine(home: resolved, environment: environment)
        engine.observe([record])
        let info = engine.info(for: record.identity)
        try check(info?.taskName.value == "Python betiği: wait.py" && info?.project?.value == "live",
                  "a real child is identified from its command line and directory (\(info?.title ?? "none"))")
        try check(Planted.survivors(in: engine).isEmpty, "a real child's secrets do not survive identification")
        let open = engine.openFiles(of: record.identity)
        try check(open.map { $0.files + $0.connections + $0.channels + $0.other > 0 } == true,
                  "open descriptors are counted by type on request")
        process.terminate()
        process.waitUntilExit()
        try check(engine.openFiles(of: record.identity) == nil, "an exited process has no open file answer")
    }

    /// Counts over this user's processes. Prints no names, paths or arguments.
    static func identityCoverage() {
        func footprint() -> Double { Double(ProcessRecord.counters(getpid())?.footprint ?? 0) / 1e6 }
        let records = ProcessRecord.collect()
        SignalLedger.shared.observe(records.values)
        // The permission of whatever runs this is only reported, never used.
        print("ACCESS probe=\(FullDiskProbe.shared.level())")
        var environment = IdentityEngine.Environment()
        environment.access = { .standard }
        let engine = IdentityEngine(environment: environment)
        let clock = ContinuousClock()
        let before = footprint()
        let first = clock.measure { engine.observe(records.values) }
        let after = footprint()
        let again = ProcessRecord.collect()
        let added = again.values.filter { records[$0.identity.pid]?.identity != $0.identity }.count
        let steady = clock.measure { for _ in 0..<20 { engine.observe(again.values) } }
        let infos = records.values.compactMap { engine.info(for: $0.identity) }
        print("IDENTITY processes=\(records.count) identified=\(infos.count) newOnSecondSample=\(added)")
        for family in ProcessFamily.allCases {
            let group = infos.filter { $0.family == family }
            guard !group.isEmpty else { continue }
            func count(_ confidence: Confidence) -> Int { group.filter { $0.taskName.confidence == confidence }.count }
            print("FAMILY \(family.rawValue) total=\(group.count) verified=\(count(.verified)) likely=\(count(.likely)) "
                  + "unknown=\(count(.unknown)) project=\(group.filter { $0.project != nil }.count) "
                  + "launcher=\(group.filter { $0.launcher != nil }.count)")
        }
        print("COST firstPass=\(first) twentySteadyPasses=\(steady) "
              + String(format: "footprintBefore=%.2fMB after=%.2fMB", before, after))
    }
}
