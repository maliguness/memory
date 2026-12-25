import Foundation

// One rule per process family. "Doğrulandı" needs an authoritative link: the executable or bundle
// path, an exact match with configured metadata, or the application's own record. A name pattern,
// a folder or a port only makes something "Muhtemel".

struct IdentityRules {
    let record: ProcessRecord
    let facts: CommandFacts
    let sources: IdentitySources
    let project: ProjectInfo?
    /// Server name of an identified ancestor, and whether this process may belong to it.
    let parentServer: String?

    private var path: String { record.path ?? "" }
    private var executable: String { record.executableName }
    private var lowered: String { executable.lowercased() }

    static func isRuntime(_ executable: String) -> Bool {
        let name = executable.lowercased()
        return name.hasPrefix("python")
            || ["node", "bun", "deno", "npx", "bunx", "uv", "uvx", "pipx", "java"].contains(name)
    }

    /// The families whose command line is read. Shells and unknown programs are never among them.
    static func needsArguments(_ record: ProcessRecord) -> Bool {
        let name = record.executableName.lowercased()
        return isRuntime(name) || record.isMATLABEntry || name == "xcodebuild" || name == "debugserver"
            || nestedBundle(record.path ?? "")
    }

    static func nestedBundle(_ path: String) -> Bool { path.components(separatedBy: ".app/").count > 2 }

    private var bundlePath: String? {
        path.range(of: ".app/").map { String(path[..<$0.upperBound].dropLast()) }
    }

    func identify() -> ProcessIdentityInfo {
        guard record.path != nil else { return .unidentified() }
        var info: ProcessIdentityInfo
        if lowered == "codex" || lowered.hasPrefix("codex-") { info = codex() }
        else if executable == "claude" || path.contains("/.local/share/claude/versions/") { info = claude() }
        else if record.isMATLABEntry { info = matlab() }
        else if Self.isRuntime(executable) { info = runtime() }
        else if let server = toolServer() { info = server }
        else if let tool = buildTool() { info = tool }
        else if lowered == "prl_vm_app" || path.contains("com.apple.Virtualization.VirtualMachine") {
            info = named(.virtualMachine, .virtualMachine, "Sanal makine", .verified)
        } else if path.contains("/Docker.app/") {
            info = owned(named(.container, .container, "Docker altyapısı", .verified))
        } else if path.contains(".xpc/") || path.contains(".appex/") { info = service() }
        else if bundlePath != nil { info = bundled() }
        else if Policy.isCodex(record) { info = codex() }
        else if ["zsh", "bash", "fish", "sh", "tcsh", "ksh"].contains(lowered) {
            info = named(.shell, .shell, "Terminal oturumu", .verified)
        } else if ["/System/", "/usr/libexec/", "/usr/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix) {
            info = named(.systemService, .system,
                         lowered.hasPrefix("mdworker") ? "Spotlight dizinleme" : "macOS arka plan işi", .verified)
        } else { info = .unidentified() }
        info.evidence.insert(.executablePath)
        if info.project == nil,
           [.claudeCode, .codex, .mcpServer, .node, .python, .java, .matlab, .shell, .buildTool, .other]
            .contains(info.family), let project {
            info.project = Claim(project.name, .likely)
            info.evidence.insert(.workingDirectory)
        }
        return info
    }

    private func named(_ family: ProcessFamily, _ kind: TaskKind, _ name: String,
                       _ confidence: Confidence) -> ProcessIdentityInfo {
        ProcessIdentityInfo(family: family, kind: kind, taskName: Claim(name, confidence))
    }

    /// Adds the application whose bundle the executable is in.
    private func owned(_ info: ProcessIdentityInfo) -> ProcessIdentityInfo {
        guard let bundlePath else { return info }
        var info = info
        let bundle = sources.bundle(bundlePath)
        info.app = Claim(bundle.name, .verified)
        info.bundleID = bundle.id
        return info
    }

    // MARK: Agents

    private func codex() -> ProcessIdentityInfo {
        let info = named(.codex, .codex, "Codex", .verified)
        return path.hasPrefix("/Applications/") ? owned(info) : info
    }

    private func claude() -> ProcessIdentityInfo {
        guard let session = sources.claudeSession(record.identity) else {
            return named(.claudeCode, .claudeSession, "Claude Code süreci", .likely)
        }
        var info = named(.claudeCode, .claudeSession,
                         session.interactive ? "Claude Code oturumu" : "Claude Code arka plan görevi", .verified)
        info.evidence.insert(.sessionFile)
        if session.fromDesktopApp { info.app = Claim("Claude", .verified) }
        return info
    }

    private func matlab() -> ProcessIdentityInfo {
        let flags = facts.flags
        let (kind, name): (TaskKind, String)
        if flags.contains("-dmlworker") { (kind, name) = (.matlabWorker, "MATLAB paralel hesap işçisi") }
        else if !flags.isDisjoint(with: ["-engine", "-automation", "-mpasession"]) {
            (kind, name) = (.matlabEngine, "MATLAB Engine oturumu")
        } else if flags.contains("-batch") { (kind, name) = (.matlabBatch, "MATLAB toplu işi") }
        else if flags.contains("-nodesktop") { (kind, name) = (.matlab, "MATLAB (penceresiz)") }
        else { (kind, name) = (.matlab, "MATLAB") }
        var info = owned(named(.matlab, kind, name, .verified))
        if !flags.isEmpty { info.evidence.insert(.commandLine) }
        return info
    }

    // MARK: MCP servers

    private func server(_ name: String, _ confidence: Confidence, _ evidence: EvidenceKind) -> ProcessIdentityInfo {
        var info = named(.mcpServer, .mcpServer, "MCP sunucusu: " + name, confidence)
        info.evidence = [evidence]
        return info
    }

    /// A Claude Desktop extension says which it is by the folder it runs from.
    private func extensionServer() -> ProcessIdentityInfo? {
        let marker = "/Claude/Claude Extensions/"
        for candidate in [path, facts.scriptPath ?? ""] {
            guard let range = candidate.range(of: marker),
                  let folder = candidate[range.upperBound...].split(separator: "/").first,
                  let name = Redaction.name(folder.split(separator: ".").last.map(String.init)) else { continue }
            var info = server(name, .verified, .extensionFolder)
            info.app = Claim("Claude", .verified)
            return info
        }
        return nil
    }

    /// An MCP server that is not run by a language runtime. The configurations are not read for
    /// macOS's own programs and shells, which come and go all the time.
    private func toolServer() -> ProcessIdentityInfo? {
        guard !["/System/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/bin/", "/sbin/", "/Library/Apple/"]
            .contains(where: path.hasPrefix) else { return nil }
        return configuredServer() ?? patternServer()
    }

    private func configuredServer() -> ProcessIdentityInfo? {
        let targets = Set([facts.scriptPath, facts.module, facts.package].compactMap { $0.map(Opaque.init) })
        let runner = facts.runner.flatMap(ServerEntry.group)
        // A console script runs under an interpreter, so its own name and path count too.
        let paths = Set([path, facts.scriptPath].compactMap { $0.map(Opaque.init) })
        let commands = Set([lowered, facts.package?.lowercased()].compactMap { $0.map(Opaque.init) })
        var matches: [(name: String, confidence: Confidence)] = []
        for entry in sources.servers(projectRoot: project?.root) {
            if let target = entry.target, targets.contains(target),
               entry.targetIsPath || (runner != nil && entry.group == runner) {
                matches.append((entry.name, .verified))
            } else if entry.isDirect, let configured = entry.path, paths.contains(configured) {
                matches.append((entry.name, .verified))
            } else if entry.isDirect, commands.contains(entry.command) {
                matches.append((entry.name, .likely))
            } else if entry.isXcrun, entry.target == Opaque(lowered), path.contains("/Developer/usr/bin/") {
                matches.append((entry.name, .verified))
            }
        }
        // The same command under two names does not say which one this is.
        guard let best = matches.map(\.confidence).max(),
              Set(matches.filter { $0.confidence == best }.map(\.name)).count == 1,
              let match = matches.first(where: { $0.confidence == best }) else { return nil }
        return server(match.name, best, .configuredServer)
    }

    private func patternServer() -> ProcessIdentityInfo? {
        let words = [facts.package, facts.module, facts.script, executable].compactMap { $0 }
        guard let word = words.first(where: { word in
            let lower = word.lowercased()
            return lower.hasPrefix("@modelcontextprotocol/")
                || ProcessRole.mcpMarker(lower.split(separator: "/").last.map(String.init) ?? lower)
        }) else { return nil }
        let short = word.split(separator: "/").last.map(String.init) ?? word
        guard let name = Redaction.name(short) else { return nil }
        return server(name, .likely, .namePattern)
    }

    // MARK: Runtimes

    private func runtime() -> ProcessIdentityInfo {
        if facts.package == "@anthropic-ai/claude-code" { return claude() }
        if let info = extensionServer() ?? configuredServer() ?? patternServer() { return info }
        let family: ProcessFamily = lowered.hasPrefix("python") || ["uv", "uvx", "pipx"].contains(lowered)
            ? .python : lowered == "java" ? .java : .node
        var info = family == .java ? java() : family == .python ? python() : node()
        // A server's child is taken for a part of it only when it has no clearer task of its own.
        if let parentServer, info.kind == .unknown || info.kind == .script {
            var part = named(.mcpServer, .mcpServer, "MCP sunucusu: " + parentServer, .likely)
            part.evidence = [.processTree]
            return part
        }
        if facts.runner != nil, info.kind != .unknown { info.evidence.insert(.commandLine) }
        return path.hasPrefix("/Applications/") ? owned(info) : info
    }

    private static let tools: [String: (kind: TaskKind, name: String)] = [
        "vite": (.devServer, "Geliştirme sunucusu (Vite)"), "next": (.devServer, "Geliştirme sunucusu (Next.js)"),
        "nuxt": (.devServer, "Geliştirme sunucusu (Nuxt)"), "astro": (.devServer, "Geliştirme sunucusu (Astro)"),
        "webpack-dev-server": (.devServer, "Geliştirme sunucusu"),
        "uvicorn": (.webServer, "Web sunucusu"), "gunicorn": (.webServer, "Web sunucusu"),
        "flask": (.webServer, "Web sunucusu"), "streamlit": (.webServer, "Streamlit uygulaması"),
        "http.server": (.webServer, "Basit web sunucusu"),
        "webpack": (.build, "Proje derlemesi"), "tsc": (.build, "TypeScript derlemesi"),
        "esbuild": (.build, "Proje derlemesi"), "tailwindcss": (.build, "Stil derlemesi"),
        "jest": (.test, "Testler"), "vitest": (.test, "Testler"), "pytest": (.test, "Testler"),
        "playwright": (.test, "Tarayıcı testleri"), "eslint": (.check, "Kod denetimi"),
        "prettier": (.check, "Kod biçimlendirme"), "tsserver": (.check, "Kod yazma yardımcısı"),
        "pip": (.packageInstall, "Paket kurulumu"), "pip3": (.packageInstall, "Paket kurulumu"),
        "jupyter": (.notebook, "Jupyter"), "jupyter-lab": (.notebook, "Jupyter Lab"),
        "jupyter-notebook": (.notebook, "Jupyter Notebook"), "celery": (.script, "Arka plan iş kuyruğu")
    ]

    private static let npmScripts: [String: (kind: TaskKind, name: String)] = [
        "dev": (.devServer, "Geliştirme sunucusu"), "start": (.devServer, "Geliştirme sunucusu"),
        "serve": (.devServer, "Geliştirme sunucusu"), "preview": (.devServer, "Önizleme sunucusu"),
        "build": (.build, "Proje derlemesi"), "test": (.test, "Testler"), "lint": (.check, "Kod denetimi")
    ]

    private func node() -> ProcessIdentityInfo {
        if let key = facts.npmScript {
            // Unlisted script names are not shown.
            let task = Self.npmScripts[key] ?? (.projectCommand, "Proje komutu")
            let declared = project?.scripts.contains(Opaque(key)) == true
            var info = named(.node, task.kind, task.name, declared ? .verified : .likely)
            if declared, let project {
                info.project = Claim(project.name, .verified)
                info.evidence = [.projectFile]
            }
            return info
        }
        let words = [facts.script, facts.package].compactMap { $0?.lowercased() }
        if let task = words.lazy.compactMap({ Self.tools[$0] }).first {
            return named(.node, task.kind, task.name, .likely)
        }
        if let package = facts.package,
           let name = Redaction.name(package.split(separator: "/").last.map(String.init)) {
            return named(.node, .script, "Node.js aracı: " + name, .likely)
        }
        if let script = facts.script { return named(.node, .script, "Node.js betiği: " + script, .likely) }
        return .unidentified(.node, name: "Node.js işlemi")
    }

    private func python() -> ProcessIdentityInfo {
        if facts.module == "ipykernel_launcher" || facts.module == "ipykernel" {
            return named(.python, .notebook, "Jupyter çekirdeği", .verified)
        }
        let words = [facts.module, facts.script, facts.package].compactMap { $0?.lowercased() }
        if let task = words.lazy.compactMap({ Self.tools[$0] }).first {
            return named(.python, task.kind, task.name, .likely)
        }
        if let module = facts.module { return named(.python, .script, "Python modülü: " + module, .likely) }
        if let script = facts.script { return named(.python, .script, "Python betiği: " + script, .likely) }
        if let name = facts.package.flatMap({ Redaction.name($0) }) {
            return named(.python, .script, "Python aracı: " + name, .likely)
        }
        return .unidentified(.python, name: "Python işlemi")
    }

    private func java() -> ProcessIdentityInfo {
        switch facts.mainClass?.split(separator: ".").last {
        case "GradleDaemon": return named(.java, .build, "Gradle derleme hizmeti", .verified)
        case "GradleWrapperMain": return named(.java, .build, "Gradle derlemesi", .verified)
        case "KotlinCompileDaemon": return named(.java, .build, "Kotlin derleme hizmeti", .verified)
        default: break
        }
        if let jar = facts.script {
            return named(.java, .script, "Java uygulaması: " + jar, .likely)
        }
        return .unidentified(.java, name: "Java işlemi")
    }

    // MARK: Tools and applications

    private func buildTool() -> ProcessIdentityInfo? {
        let developer = ["/Developer/usr/", "/Developer/Toolchains/", "/CommandLineTools/", ".xctoolchain/",
                         "/SharedFrameworks/"].contains(where: path.contains)
        guard developer else { return nil }
        var info: ProcessIdentityInfo
        if lowered == "debugserver" {
            let target = facts.attachedPID.map { " (PID \($0))" } ?? ""
            info = named(.buildTool, .debugger, "Hata ayıklayıcı" + target, .verified)
        } else if lowered == "xcodebuild" {
            let scheme = facts.scheme.map { " (\($0))" } ?? ""
            info = named(.buildTool, .build, "Xcode derlemesi" + scheme, .verified)
        } else if ["swift-frontend", "swift-driver", "swift-build", "swiftc", "clang", "ld", "ibtool", "actool",
                   "xcbbuildservice", "swbbuildservice"].contains(lowered) {
            info = named(.buildTool, .build, "Derleme", .verified)
        } else { return nil }
        return owned(info)
    }

    private func service() -> ProcessIdentityInfo {
        if bundlePath != nil {
            var info = owned(named(.appHelper, .service, "", .verified))
            info.taskName = Claim((info.app?.value ?? "Uygulama") + " · yardımcı hizmet", .verified)
            return info
        }
        return named(.systemService, .service, "macOS yardımcı hizmeti", .verified)
    }

    private func bundled() -> ProcessIdentityInfo {
        guard let bundlePath else { return .unidentified() }
        let app = sources.bundle(bundlePath).name
        let main = path.hasPrefix(bundlePath + "/Contents/MacOS/") && !Self.nestedBundle(path)
        if main { return owned(named(.app, .application, app, .verified)) }
        let helper = Self.nestedBundle(path) || lowered.contains("helper") || lowered.contains("crashpad")
            || facts.chromiumType != nil
        guard helper else {
            let tool = Redaction.name(executable) ?? "araç"
            return owned(named(.appHelper, .appTool, app + " aracı: " + tool, .likely))
        }
        let task: (kind: TaskKind, name: String)?
        switch (facts.chromiumType, facts.utility) {
        case ("renderer", _): task = (.windowDrawing, "pencere çizimi")
        case ("gpu-process", _): task = (.graphics, "ekran görüntüsü işleme")
        case (_, "network.mojom.NetworkService"): task = (.network, "ağ bağlantıları")
        case (_, "audio.mojom.AudioService"): task = (.audio, "ses")
        case (_, "node.mojom.NodeService"): task = (.appHelper, "arka plan işlemleri")
        case (_, "storage.mojom.StorageService"): task = (.appHelper, "veri saklama")
        case (_, "video_capture.mojom.VideoCaptureService"): task = (.appHelper, "kamera görüntüsü")
        case ("crashpad-handler", _): task = (.crashReporter, "çökme raporlayıcı")
        default: task = lowered.contains("crashpad") ? (.crashReporter, "çökme raporlayıcı") : nil
        }
        var info = owned(named(.appHelper, task?.kind ?? .appHelper,
                               app + " · " + (task?.name ?? "yardımcı süreç"), task == nil ? .likely : .verified))
        if facts.chromiumType != nil { info.evidence = [.commandLine] }
        return info
    }
}
