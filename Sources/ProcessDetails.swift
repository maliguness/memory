import Darwin
import Foundation

enum ProcessRole: String {
    case matlab = "MATLAB"
    case matlabEngine = "MATLAB Engine"
    case claude = "Claude"
    case codex = "Codex"
    case chatGPT = "ChatGPT"
    case python = "Python"
    case node = "Node.js"
    case mcp = "MCP"
    case shell = "Terminal"
    case helper = "Yardımcı"
    case other = "Süreç"

    var isProtectedFamily: Bool { self == .codex || self == .chatGPT }

    static func identify(_ record: ProcessRecord, arguments: [String]) -> Self {
        let executable = record.executableName.lowercased()
        let name = record.name.lowercased()
        let path = record.path?.lowercased() ?? ""
        if Policy.isCodex(record) { return .codex }
        if path.contains("/chatgpt.app/") || name == "chatgpt" { return .chatGPT }
        if record.isMATLABEntry {
            let engine = arguments.contains { ["-engine", "-automation", "-mpasession"].contains($0.lowercased()) }
            return engine ? .matlabEngine : .matlab
        }
        if executable == "claude" || path.contains("/claude.app/") || name == "claude" { return .claude }

        // Inspect the executable or the first actual module/script entry point.
        // A client may pass MCP options or filenames to an unrelated entry point.
        let runtime = executable.hasPrefix("python") || ["node", "bun", "uvx", "deno", "npx"].contains(executable)
        if mcpMarker(executable) { return .mcp }
        if runtime, let entry = entryPoint(arguments) {
            let components = entry.lowercased().split(separator: "/")
            let basename = components.last.map(String.init) ?? ""
            if mcpMarker(basename)
                || components.contains("@modelcontextprotocol")
                || (components.contains("node_modules") && components.contains(where: { mcpMarker(String($0)) })) {
                return .mcp
            }
        }
        if executable.hasPrefix("python") || name == "python" { return .python }
        if ["node", "bun", "deno", "npx"].contains(executable) || name == "node" { return .node }
        if ["zsh", "bash", "fish", "sh", "tcsh", "ksh"].contains(executable) { return .shell }
        if ["helper", "agent", "daemon", "service", "worker", "server"].contains(where: { name.contains($0) }) {
            return .helper
        }
        return .other
    }
    static func mcpMarker(_ value: String) -> Bool {
        value == "mcp" || value.hasPrefix("mcp-") || value.hasPrefix("mcp_") || value.hasPrefix("mcp.")
            || value.hasSuffix("-mcp") || value.hasSuffix("_mcp") || value.hasSuffix("-mcp-server")
    }

    private static func entryPoint(_ arguments: [String]) -> String? {
        var args = arguments.dropFirst()
        let flags: Set<String> = ["-u", "-B", "-I", "-E", "-s", "-S", "-O", "-OO", "-y", "--yes",
                                  "--isolated", "--no-cache", "--no-warnings", "--enable-source-maps",
                                  "--experimental-strip-types", "run"]
        while let flag = args.first, flags.contains(flag) { args = args.dropFirst() }
        guard let first = args.first else { return nil }
        if ["-m", "--", "--from"].contains(first) { return args.dropFirst().first }
        if first.hasPrefix("--from=") { return String(first.dropFirst(7)) }
        return first.hasPrefix("-") ? nil : first
    }

}

struct ProcessContext {
    let role: ProcessRole
    let session: String?
    var measuredAt: ContinuousClock.Instant = .now

    static func read(_ record: ProcessRecord, previous: ProcessContext?, previousPath: String?) -> Self {
        if let previous, previousPath == record.path, previous.measuredAt.duration(to: .now) < .seconds(20) {
            return previous
        }
        let executable = record.executableName.lowercased()
        let needsArguments = record.isMATLABEntry || executable.hasPrefix("python")
            || ["node", "bun", "uvx", "deno", "npx"].contains(executable)
        let arguments = needsArguments ? arguments(record.identity.pid) : []
        let role = ProcessRole.identify(record, arguments: arguments)
        let session: String?
        if role == .matlabEngine { session = "Engine oturumu" }
        else if record.isMATLABEntry && arguments.contains("-batch") { session = "MATLAB toplu iş" }
        else if record.isMATLABEntry && arguments.contains("-nodesktop") { session = "MATLAB masaüstü olmadan" }
        else if role == .claude && executable == "claude" && record.path?.contains("/Applications/Claude.app/") != true {
            session = projectName(record.identity.pid).map { "Claude Code · " + $0 } ?? "Claude Code · proje bilinmiyor"
        } else if [.matlab, .python, .node, .mcp, .shell, .codex, .claude].contains(role) {
            session = projectName(record.identity.pid)
        } else { session = nil }
        guard let live = ProcessRecord.bsdInfo(record.identity.pid),
              ProcessRecord.identity(live) == record.identity else {
            return Self(role: ProcessRole.identify(record, arguments: []), session: nil)
        }
        return Self(role: role, session: session)
    }

    // Parse argv only. Environment variables and complete command lines are never retained.
    static func arguments(_ pid: pid_t, limit: Int = 32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= 1_048_576 else { return [] }
        var data = [UInt8](repeating: 0, count: size)
        let status = data.withUnsafeMutableBytes {
            sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0)
        }
        guard status == 0, size > 4,
              let endPath = data[4..<size].firstIndex(of: 0) else { return [] }
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0 else { return [] }
        var cursor = endPath + 1
        while cursor < size, data[cursor] == 0 { cursor += 1 }
        var args: [String] = []
        for _ in 0..<min(Int(count), limit) {
            guard cursor < size, let end = data[cursor..<size].firstIndex(of: 0) else { break }
            args.append(String(decoding: data[cursor..<end].prefix(2048), as: UTF8.self))
            cursor = end + 1
        }
        return args
    }

    static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func projectName(_ pid: pid_t) -> String? {
        guard let cwd = workingDirectory(pid) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = PathGuard(home: home)
        paths.level = FullDiskProbe.shared.level()
        return projectName(workingDirectory: cwd, home: home, paths: paths)
    }

    /// The folder name of the nearest project from `cwd` upwards. Markers are looked for only through
    /// `paths`, so that no protected folder is touched, through a link either.
    static func projectName(workingDirectory cwd: String, home: String, paths: PathGuard) -> String? {
        guard cwd.hasPrefix(home + "/"), !cwd.hasPrefix(home + "/Library/"),
              !cwd.hasPrefix(home + "/.Trash/") else { return nil }

        // Plain strings: building URLs can itself look at the file system.
        var directory = cwd
        for _ in 0..<6 where directory != home {
            let marked = [".git", "pyproject.toml", "package.json", "Cargo.toml", "Package.swift"].contains {
                paths.resolve(directory + "/" + $0) != nil
            }
            if marked { return (directory as NSString).lastPathComponent }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return nil
    }
}

struct ProcessRow: Identifiable {
    let record: ProcessRecord
    let depth: Int
    let parentName: String?
    let context: ProcessContext
    let cpu: Double?
    let recommendation: Recommendation
    let target: QuitTarget?
    let owner: String?
    let dependency: String?

    var id: ProcessIdentity { record.identity }

    func matches(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        if let pid = pid_t(text) { return record.identity.pid == pid }
        return [record.name, record.executableName, displayName, context.role.rawValue, owner ?? "", context.session ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(text) }
    }
    var displayName: String {
        if record.isMATLABEntry { return context.role.rawValue }
        return record.name
    }
}

enum ProcessTree {
    static func ordered(_ records: [ProcessRecord]) -> [(ProcessRecord, Int)] {
        let byPID = Dictionary(uniqueKeysWithValues: records.map { ($0.identity.pid, $0) })
        var children: [pid_t: [ProcessRecord]] = [:]
        var roots: [ProcessRecord] = []
        let ranked = records.sorted(by: larger)
        for record in ranked {
            if let parent = record.parent(in: byPID) { children[parent.identity.pid, default: []].append(record) }
            else { roots.append(record) }
        }

        var weighted: [(record: ProcessRecord, peak: UInt64)] = []
        for root in roots {
            var pending = [root]
            var largest: UInt64 = 0
            while let member = pending.popLast() {
                let footprint = member.counters?.footprint ?? 0
                largest = max(largest, footprint)
                pending.append(contentsOf: children[member.identity.pid, default: []])
            }
            weighted.append((root, largest))
        }
        let rankedRoots = weighted.sorted { a, b in
            a.peak == b.peak ? a.record.identity.pid < b.record.identity.pid : a.peak > b.peak
        }.map(\.record)
        var visited: Set<pid_t> = []
        var result: [(ProcessRecord, Int)] = []
        // Remaining records cover a malformed or cyclic snapshot without losing rows.
        for root in rankedRoots + ranked where !visited.contains(root.identity.pid) {
            var stack: [(ProcessRecord, Int)] = [(root, 0)]
            while let (record, depth) = stack.popLast() {
                guard visited.insert(record.identity.pid).inserted else { continue }
                result.append((record, depth))
                stack.append(contentsOf: children[record.identity.pid, default: []].reversed().map { ($0, depth + 1) })
            }
        }
        return result
    }

    private static func larger(_ a: ProcessRecord, _ b: ProcessRecord) -> Bool {
        let first = a.counters?.footprint ?? 0, second = b.counters?.footprint ?? 0
        return first == second ? a.identity.pid < b.identity.pid : first > second
    }
}
