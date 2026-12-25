import Foundation

// The files identification reads. Each one is read only to take a few named fields, is size-capped,
// and is read again only when it changes. Nothing else from them is kept. Every access goes through
// `PathGuard` first.
//
// The caches are bounded by count, and each entry by what it may hold: at most `fileLimit` files of
// `serverLimit` servers or `scriptLimit` script digests, and `bundleLimit` application names of at
// most 192 bytes with a 96 byte identifier. At about 370 bytes a server that is under 300 KB.

struct ProjectInfo: Equatable {
    let name: String
    let root: String
    /// Names of the package.json scripts, as digests. Their commands are not kept.
    let scripts: Set<Opaque>
}

/// One configured MCP server: its name, and digests of its command and of what the command runs.
struct ServerEntry: Equatable {
    let name: String
    /// The language runner group of the command, nil when it is a program of its own.
    let group: Int?
    /// Whether the command is a program that identifies the server by itself.
    let isDirect: Bool
    let isXcrun: Bool
    let command: Opaque
    /// The command, when it was configured as an absolute path.
    let path: Opaque?
    /// Package, module or absolute script path.
    let target: Opaque?
    let targetIsPath: Bool

    static func group(_ runner: String) -> Int? {
        if ["node", "npm", "npx", "bun", "bunx", "deno"].contains(runner) { return 0 }
        return runner.hasPrefix("python") || ["uv", "uvx", "pipx"].contains(runner) ? 1 : nil
    }

    init?(name: String, command: String, arguments: [String]) {
        guard let name = Redaction.name(name), !command.isEmpty else { return nil }
        let base = (command as NSString).lastPathComponent
        let lowered = base.lowercased()
        self.name = name
        group = Self.group(lowered)
        isXcrun = lowered == "xcrun"
        isDirect = group == nil && !["sh", "bash", "zsh", "env", "xcrun", "java", "docker", "podman"]
            .contains(lowered)
        self.command = Opaque(lowered)
        path = command.hasPrefix("/") ? Opaque(command) : nil
        if isXcrun {
            target = Redaction.package(arguments.first).map { Opaque($0.lowercased()) }
            targetIsPath = false
        } else {
            let facts = CommandFacts.parse(executable: base, arguments: [command] + arguments)
            let found = facts.scriptPath ?? facts.module ?? facts.package
            target = found.map(Opaque.init)
            targetIsPath = found?.hasPrefix("/") == true
        }
    }
}

struct ClaudeSession: Equatable {
    /// Whether a person is in the session.
    let interactive: Bool
    let fromDesktopApp: Bool
}

struct ClaudeState: Equatable {
    enum Status { case busy, idle }
    let status: Status
    /// When the session last wrote the status; nil when it does not say.
    let since: Date?
}

/// A validated session record as far as the session list needs it. The identifiers are digests.
struct ClaudeSessionRecord {
    let session: ClaudeSession
    let state: ClaudeState?
    let sessionID: Opaque?
    let hostID: Opaque?
    /// The title in Claude's sidebar. To be shown only: never written, logged or dumped.
    let title: String?
    /// Only to place the session in a project: it is not to be kept.
    let workingDirectory: String?
}

/// Where a session works. `key` groups sessions of one project; `name` is nil where the folder may
/// not be shown.
struct SessionProject: Equatable {
    enum Basis { case marked, folder, protected, notShown }
    let key: Opaque
    let name: String?
    let basis: Basis
}

final class IdentitySources {
    let home: String
    private let paths: PathGuard
    private struct Stamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
        let size: Int
    }
    private struct Application {
        let name: String
        let id: String?
    }
    static let fileLimit = 10
    static let bundleLimit = 128
    static let serverLimit = 64
    static let scriptLimit = 128
    private var files: [Opaque: (stamp: Stamp, value: Any)] = [:]
    /// Least recently used first.
    private var fileOrder: [Opaque] = []
    private var bundles: [Opaque: Application] = [:]
    private let access: () -> AccessLevel

    var cachedFiles: Int { files.count }
    var cachedBundles: Int { bundles.count }

    init(home: String, access: @escaping () -> AccessLevel = { .standard },
         look: @escaping (String) -> PathGuard.Node? = PathGuard.lookUp,
         mounts: @escaping () -> [PathGuard.Mount] = PathGuard.mountTable) {
        self.home = home
        self.access = access
        paths = PathGuard(home: home, look: look, mounts: mounts)
    }

    /// Whether the permission was given or taken away since the last look. What was answered under
    /// the other level is dropped.
    func accessChanged() -> Bool {
        let level = access()
        guard level != paths.level else { return false }
        paths.level = level
        files = [:]
        fileOrder = []
        bundles = [:]
        return true
    }

    /// Called before a round of lookups: volumes come and go.
    func refresh() { paths.refresh() }

    /// An open regular file no larger than `limit`, outside the protected folders.
    private func open(_ path: String, limit: Int) -> (file: Int32, stamp: Stamp)? {
        guard let resolved = paths.resolve(path) else { return nil }
        // Refuses a link put anywhere in the path since it was resolved.
        let file = Darwin.open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        // It may have been replaced otherwise, so the open file itself is checked.
        guard let info = paths.admit(file, as: resolved), info.st_size <= limit else {
            close(file)
            return nil
        }
        return (file, Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                            size: Int(info.st_size)))
    }

    private static func contents(_ file: Int32, size: Int) -> Data? {
        var data = Data(count: size)
        var done = 0
        while done < size {
            let count = data.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress! + done, size - done) }
            guard count > 0 else { return nil }
            done += count
        }
        return data
    }

    private func cached<Value>(_ path: String, limit: Int, parse: (Data) -> Value) -> Value? {
        guard let opened = open(path, limit: limit) else { return nil }
        defer { close(opened.file) }
        let key = Opaque(path)
        if let known = files[key], known.stamp == opened.stamp, let value = known.value as? Value {
            if fileOrder.last != key {
                fileOrder.removeAll { $0 == key }
                fileOrder.append(key)
            }
            return value
        }
        let value: Value? = autoreleasepool {
            Self.contents(opened.file, size: opened.stamp.size).map(parse)
        }
        if let value {
            fileOrder.removeAll { $0 == key }
            if files[key] == nil, files.count >= Self.fileLimit { files[fileOrder.removeFirst()] = nil }
            fileOrder.append(key)
            files[key] = (opened.stamp, value)
        }
        return value
    }

    private static func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: Application bundles

    func bundle(_ path: String) -> (name: String, id: String?) {
        let key = Opaque(path)
        if let known = bundles[key] { return (known.name, known.id) }
        let folder = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let plist: [String: Any]? = autoreleasepool {
            guard let opened = open(path + "/Contents/Info.plist", limit: 1_048_576) else { return nil }
            defer { close(opened.file) }
            return Self.contents(opened.file, size: opened.stamp.size).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
            }
        }
        let declared = (plist?["CFBundleDisplayName"] ?? plist?["CFBundleName"]) as? String
        let value = Application(name: Redaction.name(declared) ?? Redaction.name(folder) ?? "Uygulama",
                                id: (plist?["CFBundleIdentifier"] as? String).flatMap { Redaction.package($0) })
        if bundles.count >= Self.bundleLimit { bundles = [:] }
        bundles[key] = value
        return (value.name, value.id)
    }

    // MARK: Projects

    /// The nearest folder with a project marker, from the working directory upwards.
    func project(workingDirectory cwd: String) -> ProjectInfo? {
        guard holdsProjects(cwd) else { return nil }
        var directory = cwd
        for _ in 0..<6 where directory != home && directory != "/Volumes" && directory != "/" {
            if let project = project(root: directory) { return project }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The home folder without its hidden folders and Library, apart from the cloud folders in the
    /// latter; with the permission, other local volumes too.
    private func holdsProjects(_ cwd: String) -> Bool {
        guard paths.isOpen(cwd) else { return false }
        guard cwd.hasPrefix(home + "/") else {
            return paths.level == .fullDisk && cwd.hasPrefix("/Volumes/")
        }
        let rest = cwd.dropFirst(home.count + 1)
        if rest.hasPrefix(".") { return false }
        return !rest.hasPrefix("Library/") || rest.hasPrefix("Library/Mobile Documents/")
            || rest.hasPrefix("Library/CloudStorage/")
    }

    private struct Manifest {
        let name: String?
        let scripts: Set<Opaque>
    }

    private func isMarked(_ root: String) -> Bool {
        [".git", "pyproject.toml", "package.json", "Cargo.toml", "Package.swift"].contains {
            paths.resolve(root + "/" + $0) != nil
        }
    }

    /// The project of a session working in `cwd`: the nearest marked folder, else the folder itself.
    /// A Claude worktree counts as the folder it was made from. nil when `cwd` is not a plain path.
    func sessionProject(workingDirectory cwd: String) -> SessionProject? {
        let parts = cwd.split(separator: "/", omittingEmptySubsequences: true)
        guard cwd.hasPrefix("/"), !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        var folder = "/" + parts.joined(separator: "/")
        let closed = folder + "/"
        if let range = closed.range(of: "/.claude/worktrees/") { folder = String(closed[..<range.lowerBound]) }
        guard holdsProjects(folder) else {
            let protected = folder.hasPrefix(home + "/") && !paths.isOpen(folder)
            return SessionProject(key: Opaque(folder), name: nil, basis: protected ? .protected : .notShown)
        }
        var directory = folder
        for _ in 0..<6 where directory != home && directory != "/Volumes" && directory != "/" {
            if isMarked(directory) {
                return SessionProject(key: Opaque(directory),
                                      name: Redaction.name((directory as NSString).lastPathComponent), basis: .marked)
            }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return SessionProject(key: Opaque(folder), name: Redaction.name((folder as NSString).lastPathComponent),
                              basis: .folder)
    }

    private func project(root: String) -> ProjectInfo? {
        guard isMarked(root) else { return nil }
        let manifest: Manifest? = cached(root + "/package.json", limit: 262_144) { data in
            let object = Self.object(data)
            let scripts = (object["scripts"] as? [String: Any])?.keys.prefix(Self.scriptLimit).map(Opaque.init) ?? []
            return Manifest(name: Redaction.package(object["name"] as? String), scripts: Set(scripts))
        }
        let python: String? = cached(root + "/pyproject.toml", limit: 262_144) { Self.pyprojectName($0) } ?? nil
        guard let name = manifest?.name ?? python ?? Redaction.name((root as NSString).lastPathComponent) else {
            return nil
        }
        return ProjectInfo(name: name, root: root, scripts: manifest?.scripts ?? [])
    }

    private static func pyprojectName(_ data: Data) -> String? {
        var section = ""
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") { section = text; continue }
            guard section == "[project]" || section == "[tool.poetry]", let pair = tomlPair(text),
                  pair.key == "name" else { continue }
            return tomlStrings(pair.value).first.flatMap { Redaction.package($0) }
        }
        return nil
    }

    // MARK: MCP servers

    /// Configured servers, of the user and of the project at `root`.
    func servers(projectRoot root: String?) -> [ServerEntry] {
        func read(_ path: String, limit: Int = 4_194_304, _ parse: (Data) -> [ServerEntry]) -> [ServerEntry] {
            cached(path, limit: limit) { data in
                // The same server set up for many projects counts once.
                var kept: [ServerEntry] = []
                for entry in parse(data) where kept.count < Self.serverLimit && !kept.contains(entry) {
                    kept.append(entry)
                }
                return kept
            } ?? []
        }
        // Only the server tables of this file are decoded; the history around them never is.
        var result = read(home + "/.claude.json") { data in
            Self.objects(named: "mcpServers", in: data).flatMap { Self.entries(Self.object($0)) }
        }
        result += read(home + "/Library/Application Support/Claude/claude_desktop_config.json") {
            Self.entries(Self.object($0)["mcpServers"])
        }
        result += read(home + "/.codex/config.toml") { Self.codexEntries($0) }
        if let root {
            result += read(root + "/.mcp.json", limit: 262_144) { Self.entries(Self.object($0)["mcpServers"]) }
        }
        return result
    }

    /// The bytes of every object that is the value of `key`, at any depth. A scan over the JSON text
    /// that follows strings and braces and decodes nothing.
    static func objects(named key: String, in data: Data) -> [Data] {
        let quote = UInt8(ascii: "\""), escape = UInt8(ascii: "\\"), colon = UInt8(ascii: ":")
        let open = UInt8(ascii: "{"), close = UInt8(ascii: "}")
        let wanted = Array(key.utf8)
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Data] in
            var result: [Data] = []
            var index = 0
            /// Moves past the string that starts here and returns its contents.
            func string() -> Range<Int> {
                let start = index + 1
                index = start
                while index < bytes.count, bytes[index] != quote { index += bytes[index] == escape ? 2 : 1 }
                let end = min(index, bytes.count)
                index += 1
                return start..<max(start, end)
            }
            func skipSpace() {
                while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
            }
            while index < bytes.count {
                guard bytes[index] == quote else { index += 1; continue }
                let found = string()
                guard found.count == wanted.count, bytes[found].elementsEqual(wanted) else { continue }
                skipSpace()
                guard index < bytes.count, bytes[index] == colon else { continue }
                index += 1
                skipSpace()
                guard index < bytes.count, bytes[index] == open else { continue }
                let start = index
                var depth = 0
                while index < bytes.count {
                    if bytes[index] == quote { _ = string(); continue }
                    if bytes[index] == open { depth += 1 }
                    if bytes[index] == close { depth -= 1 }
                    index += 1
                    if depth == 0 { break }
                }
                if depth == 0 { result.append(Data(bytes[start..<index])) }
            }
            return result
        }
    }

    private static func entries(_ table: Any?) -> [ServerEntry] {
        (table as? [String: Any] ?? [:]).compactMap { name, value in
            guard let server = value as? [String: Any], let command = server["command"] as? String else { return nil }
            return ServerEntry(name: name, command: command, arguments: server["args"] as? [String] ?? [])
        }
    }

    /// The `command` and `args` keys of each `[mcp_servers.<name>]` table. Every other key and table,
    /// the environment tables among them, is skipped without being kept.
    static func codexEntries(_ data: Data) -> [ServerEntry] {
        var result: [ServerEntry] = []
        var name: String?
        var command: String?
        var arguments: [String] = []
        var list: String?
        func finish() {
            if let name, let command, let entry = ServerEntry(name: name, command: command, arguments: arguments) {
                result.append(entry)
            }
            command = nil
            arguments = []
        }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if let open = list {
                let joined = open + " " + text
                if tomlScan(joined).closesList { arguments = tomlStrings(joined); list = nil }
                else { list = joined }
                continue
            }
            if text.hasPrefix("[") {
                finish()
                let header = text.drop { $0 == "[" }.prefix { $0 != "]" }
                let table = header.hasPrefix("mcp_servers.") ? String(header.dropFirst(12)) : ""
                let bare = table.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                name = table.isEmpty || (table == bare && table.contains(".")) ? nil : bare
                continue
            }
            guard name != nil, let pair = tomlPair(text) else { continue }
            if pair.key == "command" { command = tomlStrings(pair.value).first }
            else if pair.key == "args" {
                if tomlScan(pair.value).closesList { arguments = tomlStrings(pair.value) }
                else { list = pair.value }
            }
        }
        finish()
        return result
    }

    private static func tomlPair(_ line: String) -> (key: String, value: String)? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        return (line[..<equals].trimmingCharacters(in: .whitespaces),
                line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces))
    }

    private static func tomlStrings(_ value: String) -> [String] { tomlScan(value).strings }

    /// The quoted strings of a value, and whether a "]" stands outside them. A backslash escapes
    /// inside double quotes only; a quote that is never closed starts no string.
    private static func tomlScan(_ value: String) -> (strings: [String], closesList: Bool) {
        let text = Array(value.unicodeScalars)
        var strings: [String] = []
        var closes = false
        var index = 0
        while index < text.count {
            let quote = text[index]
            index += 1
            if quote == "]" { closes = true }
            guard quote == "\"" || quote == "'" else { continue }
            var end = index
            while end < text.count, text[end] != quote { end += quote == "\"" && text[end] == "\\" ? 2 : 1 }
            guard end < text.count else { continue }
            var content = String.UnicodeScalarView()
            content.append(contentsOf: text[index..<end])
            strings.append(String(content))
            index = end + 1
        }
        return (strings, closes)
    }

    // MARK: Claude Code sessions

    /// The session file a running Claude Code writes about itself; the `.key` files beside it are
    /// never opened. It counts only when the PID matches, the recorded process start is the same
    /// second, which is all `procStart` holds, and the session began in a later millisecond than
    /// the process: within the same one, which came first cannot be told.
    func claudeSession(_ identity: ProcessIdentity) -> ClaudeSession? {
        sessionRecord(identity).map(Self.session)
    }

    /// One read of the session file for everything the session list takes from it.
    func claudeRecord(_ identity: ProcessIdentity) -> ClaudeSessionRecord? {
        guard let object = sessionRecord(identity) else { return nil }
        func digest(_ key: String) -> Opaque? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : Opaque($0) }
        }
        return ClaudeSessionRecord(session: Self.session(object), state: Self.state(object),
                                   sessionID: digest("sessionId"), hostID: digest("hostSessionId"),
                                   title: Self.title(object["name"] as? String),
                                   workingDirectory: object["cwd"] as? String)
    }

    /// As the sidebar has it, so not redacted; only kept to one line of bounded length.
    private static func title(_ text: String?) -> String? {
        let line = String(String.UnicodeScalarView((text ?? "").unicodeScalars.filter {
            !CharacterSet.controlCharacters.union(.newlines).contains($0)
        }.prefix(200))).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    private static func session(_ object: [String: Any]) -> ClaudeSession {
        ClaudeSession(interactive: object["kind"] as? String == "interactive",
                      fromDesktopApp: object["entrypoint"] as? String == "claude-desktop")
    }

    /// What the session says it is doing now, read afresh. nil for any word but the two known ones.
    func claudeState(_ identity: ProcessIdentity) -> ClaudeState? {
        sessionRecord(identity).flatMap(Self.state)
    }

    private static func state(_ object: [String: Any]) -> ClaudeState? {
        let status: ClaudeState.Status
        switch object["status"] as? String {
        case "busy": status = .busy
        case "idle": status = .idle
        default: return nil
        }
        let updated = (object["statusUpdatedAt"] as? Int).flatMap { $0 > 0 ? Double($0) / 1_000 : nil }
        return ClaudeState(status: status, since: updated.map(Date.init(timeIntervalSince1970:)))
    }

    private func sessionRecord(_ identity: ProcessIdentity) -> [String: Any]? {
        guard let opened = open(home + "/.claude/sessions/\(identity.pid).json", limit: 65_536) else { return nil }
        defer { close(opened.file) }
        let object = Self.contents(opened.file, size: opened.stamp.size).map(Self.object) ?? [:]
        let processStart = Int(identity.startSeconds) * 1_000_000 + Int(identity.startMicros)
        guard object["pid"] as? Int == Int(identity.pid), let started = object["procStart"] as? String,
              Self.sessionStart(started) == Int(identity.startSeconds),
              let sessionStarted = object["startedAt"] as? Int,
              sessionStarted > 0, sessionStarted < Int.max / 1_000,
              sessionStarted * 1_000 > processStart else { return nil }
        return object
    }

    /// `procStart` is written like `ctime`, in UTC.
    private static func sessionStart(_ text: String) -> Int? {
        var time = tm()
        guard strptime(text, "%a %b %d %H:%M:%S %Y", &time) != nil else { return nil }
        return timegm(&time)
    }
}
