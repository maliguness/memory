import CommonCrypto
import Foundation

// The privacy boundary for command lines and files: nothing leaves them except words from a fixed
// vocabulary and short names that pass `Redaction`. Raw arguments and paths are never stored; what
// has to be compared later is kept as an `Opaque` digest.

struct Opaque: Hashable {
    private let digest: SIMD32<UInt8>

    init(_ value: String) {
        var digest = SIMD32<UInt8>()
        var value = value
        value.withUTF8 { input in
            withUnsafeMutableBytes(of: &digest) { output in
                _ = CC_SHA256(input.baseAddress, CC_LONG(input.count),
                              output.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        self.digest = digest
    }

    /// For the one digest that has to be kept across launches.
    var hex: String { (0..<32).map { String(format: "%02x", digest[$0]) }.joined() }
}

enum AccessLevel {
    case standard, fullDisk
}

/// macOS has no call that says whether Full Disk Access was granted. Opening one file that only
/// that permission covers answers it without ever showing a prompt. Nothing is read from the file,
/// and any failure counts as not granted.
final class FullDiskProbe: @unchecked Sendable {
    static let shared = FullDiskProbe()

    private let lock = NSLock()
    private let file: String
    private let lifetime: Duration
    private let canOpen: (String) -> Bool
    private var answer: (level: AccessLevel, at: ContinuousClock.Instant)?

    init(file: String = FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/Application Support/com.apple.TCC/TCC.db",
         lifetime: Duration = .seconds(60), canOpen: @escaping (String) -> Bool = FullDiskProbe.opens) {
        self.file = file
        self.lifetime = lifetime
        self.canOpen = canOpen
    }

    static func opens(_ path: String) -> Bool {
        let file = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        close(file)
        return true
    }

    /// "No" is kept for `lifetime`. "Yes" is asked again every time: acting on a permission that was
    /// just taken away could bring up the prompts this is meant to avoid.
    func level(at now: ContinuousClock.Instant = .now) -> AccessLevel {
        lock.lock()
        defer { lock.unlock() }
        if let answer, answer.level == .standard, answer.at.duration(to: now) < lifetime { return .standard }
        let level: AccessLevel = canOpen(file) ? .fullDisk : .standard
        answer = (level, now)
        return level
    }
}

/// Decides which files may be touched at all, before touching them. What is not listed here is
/// refused unlooked at. Links are followed one component at a time, and only the files that
/// identification reads can be asked for, at either access level.
///
/// - `standard`: places that cannot bring up a permission prompt, on the system's and the home
///   folder's volumes.
/// - `fullDisk`: the protected folders, the Library and other local volumes as well.
///
/// Keys, conversations, personal data and network volumes are refused at both.
final class PathGuard {
    enum Node {
        case directory, file
        case link(String)
    }

    struct Mount {
        let path: String
        /// On a disk of this Mac, so that looking at it cannot hang on a network.
        let isLocal: Bool
    }

    /// Open outside the home folder.
    private static let roots = ["/applications", "/system", "/usr", "/opt"]
    private static let fullDiskRoots = ["/library", "/volumes"]
    /// In the home folder, everything is open without the permission but these.
    private static let closedFolders: Set<String> = ["desktop", "documents", "downloads", "library", "pictures",
                                                     "movies", "music", "public", ".trash"]
    /// The only place in the Library open without it: developers' builds. Other apps' data there can
    /// bring up a prompt of its own.
    private static let libraryTree = "library/developer"
    private static let desktopConfiguration = "library/application support/claude/claude_desktop_config.json"
    /// In the home folder, never looked at.
    private static let denied = ["library/cookies", "library/httpstorages", "library/safari", "library/mail",
        "library/messages", "library/calendars", "library/photos", "library/reminders", "library/containers",
        "library/group containers", "library/application support/addressbook",
        "library/application support/callhistorydb", "library/application support/mobilesync",
        "library/application support/google", "library/application support/firefox",
        "library/application support/bravesoftware", "library/application support/microsoft edge",
        "library/application support/arc", ".ssh", ".gnupg", ".aws"]
    private static let projectFiles: Set<String> = [".git", "pyproject.toml", "package.json", "cargo.toml",
                                                    "package.swift", ".mcp.json"]

    private let look: (String) -> Node?
    private let mounted: () -> [Mount]
    private var homes: [String] = []
    /// Longest mount point first.
    private var mounts: [(path: String, isLocal: Bool)] = []
    /// The volumes open without the permission.
    private var ownVolumes: Set<String> = []
    var level = AccessLevel.standard

    init(home: String, look: @escaping (String) -> Node? = PathGuard.lookUp,
         mounts: @escaping () -> [Mount] = PathGuard.mountTable) {
        self.look = look
        mounted = mounts
        // Both spellings, in case the home folder is itself reached through a link.
        let resolved = walk(home) { _, _ in true } ?? home
        homes = [home, resolved].map(Self.folded)
        refresh()
    }

    /// Takes the mount table again. Reading it asks no file system anything.
    func refresh() {
        mounts = mounted().map { (Self.folded($0.path), $0.isLocal) }.sorted { $0.path.count > $1.path.count }
        ownVolumes = ["/"]
        if let home = homes.last, let volume = volume(of: home) { ownVolumes.insert(volume.path) }
    }

    /// Volumes are compared without regard to case, as the file system usually does.
    private static func folded(_ path: String) -> String {
        let path = path.lowercased()
        if path == "/system/volumes/data" { return "/" }
        return path.hasPrefix("/system/volumes/data/") ? String(path.dropFirst(20)) : path
    }

    private static func isWithin(_ path: String, _ folder: String) -> Bool {
        folder == "/" || path == folder || path.hasPrefix(folder + "/")
    }

    private func volume(of path: String) -> (path: String, isLocal: Bool)? {
        mounts.first { Self.isWithin(path, $0.path) }
    }

    /// Whether a folder or file there may be looked at.
    func isOpen(_ path: String) -> Bool {
        let path = Self.folded(path)
        guard let volume = volume(of: path), volume.isLocal,
              level == .fullDisk || ownVolumes.contains(volume.path),
              !path.split(separator: "/").contains(where: {
                  $0 == "keychains" || $0 == "com.apple.tcc" || $0.hasSuffix(".photoslibrary")
              }) else { return false }
        guard let home = homes.first(where: { Self.isWithin(path, $0) }) else {
            return path == "/" || Self.roots.contains { Self.isWithin(path, $0) }
                || level == .fullDisk && Self.fullDiskRoots.contains { Self.isWithin(path, $0) }
                || homes.contains { Self.isWithin($0, path) }
        }
        let rest = String(path.dropFirst(home.count + 1))
        guard let first = rest.split(separator: "/").first.map(String.init) else { return true }
        if Self.denied.contains(where: { Self.isWithin(rest, $0) }) { return false }
        // Of the agents' own folders, one configuration file and the session records. No conversations.
        if first == ".codex" { return rest == ".codex" || rest == ".codex/config.toml" }
        if first == ".claude" { return rest == ".claude" || Self.isWithin(rest, ".claude/sessions") }
        if level == .fullDisk || !Self.closedFolders.contains(first) { return true }
        // The folder leading to the open place may be passed through.
        return Self.isWithin(rest, Self.libraryTree) || Self.isWithin(Self.libraryTree, rest)
    }

    /// Whether identification reads, or checks for, a file of this name in this place.
    private func isIdentificationFile(_ path: String) -> Bool {
        let path = Self.folded(path)
        let name = (path as NSString).lastPathComponent
        if Self.projectFiles.contains(name) { return true }
        if name == "info.plist" { return path.hasSuffix(".app/contents/info.plist") }
        return homes.contains { home in
            guard path.hasPrefix(home + "/") else { return false }
            let rest = String(path.dropFirst(home.count + 1))
            if rest == ".claude.json" || rest == ".codex/config.toml" || rest == Self.desktopConfiguration { return true }
            guard rest.hasPrefix(".claude/sessions/"), rest.hasSuffix(".json") else { return false }
            let session = rest.dropFirst(17).dropLast(5)
            return !session.isEmpty && session.allSatisfy(\.isNumber)
        }
    }

    /// The path of an identification file with every link followed, or nil when it does not exist or
    /// leads anywhere not open. A link may move the file but not give it another name.
    func resolve(_ path: String) -> String? {
        guard isIdentificationFile(path) else { return nil }
        let name = (Self.folded(path) as NSString).lastPathComponent
        return walk(path) { next, isLast in
            isOpen(next) && (!isLast || (Self.folded(next) as NSString).lastPathComponent == name)
        }
    }

    /// The same rules, asked of the file that was opened: what a path led to when it was resolved
    /// may have been moved, replaced or mounted over since. Returns what is known of an admitted
    /// file, which must be a regular one with no second name.
    func admit(_ file: Int32, as path: String) -> stat? {
        var info = stat()
        var volume = statfs()
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              // A second name could belong to a file from a folder that is not allowed.
              info.st_nlink == 1,
              fstatfs(file, &volume) == 0, Self.isDisk(volume),
              level == .fullDisk || ownVolumes.contains(Self.folded(Self.text(volume.f_mntonname))),
              buffer.withUnsafeMutableBytes({ fcntl(file, F_GETPATH, $0.baseAddress!) }) != -1 else { return nil }
        let actual = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        func name(_ path: String) -> String { (Self.folded(path) as NSString).lastPathComponent }
        return isOpen(actual) && isIdentificationFile(actual) && name(actual) == name(path) ? info : nil
    }

    private func walk(_ path: String, allowed: (_ next: String, _ isLast: Bool) -> Bool) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var pending = path.split(separator: "/").reversed().map(String.init)
        var done: [String] = []
        var links = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                _ = done.popLast()
                continue
            }
            let next = "/" + (done + [part]).joined(separator: "/")
            guard allowed(next, pending.isEmpty), let node = look(next) else { return nil }
            switch node {
            case .directory: done.append(part)
            case .file:
                guard pending.isEmpty else { return nil }
                done.append(part)
            case .link(let target):
                links += 1
                guard links <= 16 else { return nil }
                if target.hasPrefix("/") { done = [] }
                pending += target.split(separator: "/").reversed().map(String.init)
            }
        }
        return "/" + done.joined(separator: "/")
    }

    /// Looks at the entry itself, never at what a link points to. A file or folder whose contents
    /// are only in the cloud is left alone: opening it would fetch it.
    static func lookUp(_ path: String) -> Node? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        case S_IFLNK:
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let length = buffer.withUnsafeMutableBytes { readlink(path, $0.baseAddress, $0.count) }
            guard length > 0, length < buffer.count else { return nil }
            return .link(String(decoding: buffer[..<length], as: UTF8.self))
        default: return nil
        }
    }

    /// The kernel's own list, without waiting for any file system. Empty, and so refusing all, on failure.
    static func mountTable() -> [Mount] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var table = Array(repeating: statfs(), count: Int(count) + 4)
        let filled = getfsstat(&table, Int32(table.count * MemoryLayout.stride(ofValue: table[0])), MNT_NOWAIT)
        guard filled > 0, Int(filled) < table.count else { return [] }
        return table.prefix(Int(filled)).map { Mount(path: text($0.f_mntonname), isLocal: isDisk($0)) }
    }

    private static func text<Value>(_ value: Value) -> String {
        withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// A file system can call itself local and still reach over a network, as some FUSE ones do.
    private static func isDisk(_ volume: statfs) -> Bool {
        ["apfs", "hfs", "exfat", "msdos", "ntfs", "udf"].contains(text(volume.f_fstypename))
            && volume.f_flags & UInt32(MNT_LOCAL) != 0
    }
}

// Plain scans rather than regular expressions: the engine behind those stays in memory.
enum Redaction {
    private typealias Scalars = [Unicode.Scalar]

    /// Known key and token prefixes, at the start of a word.
    private static let prefixes = ["sk-", "sk_live", "sk_test", "rk_live", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
        "github_pat_", "glpat-", "xoxa-", "xoxb-", "xoxp-", "xoxo-", "xoxs-", "xoxr-", "sbp_", "AIza", "ya29."]
    /// Prefixes that count only with eight more characters of their own alphabet.
    private static let longPrefixes: [(prefix: String, follows: (Unicode.Scalar) -> Bool)] = [
        ("AKIA", { isDigit($0) || isUpper($0) }), ("ASIA", { isDigit($0) || isUpper($0) }),
        ("eyJ", { isAlphanumeric($0) || $0 == "_" || $0 == "-" }),
        ("npm_", { isAlphanumeric($0) }), ("hf_", { isAlphanumeric($0) })
    ]

    private static func isDigit(_ c: Unicode.Scalar) -> Bool { "0"..."9" ~= c }
    private static func isUpper(_ c: Unicode.Scalar) -> Bool { "A"..."Z" ~= c }
    private static func isAlphanumeric(_ c: Unicode.Scalar) -> Bool {
        isDigit(c) || isUpper(c) || "a"..."z" ~= c
    }
    private static func isHex(_ c: Unicode.Scalar) -> Bool { isDigit(c) || "a"..."f" ~= c || "A"..."F" ~= c }

    private static func has(_ prefix: String, at index: Int, in text: Scalars) -> Bool {
        text[index...].starts(with: prefix.unicodeScalars)
    }

    /// The narrower test for a file path, whose folders are often long identifiers.
    static func hasKey(_ text: String) -> Bool { hasKey(Scalars(text.unicodeScalars)) }

    private static func hasKey(_ text: Scalars) -> Bool {
        text.indices.contains { index in
            if has("earer", at: index, in: text), index > 0, text[index - 1] == "B" || text[index - 1] == "b",
               index + 5 < text.count, text[index + 5].properties.isWhitespace {
                return true
            }
            guard index == 0 || !isAlphanumeric(text[index - 1]) else { return false }
            if prefixes.contains(where: { has($0, at: index, in: text) }) { return true }
            return longPrefixes.contains { item in
                guard has(item.prefix, at: index, in: text) else { return false }
                let tail = text.dropFirst(index + item.prefix.utf8.count).prefix(8)
                return tail.count == 8 && tail.allSatisfy(item.follows)
            }
        }
    }

    /// A long hex or base64 run, or an identifier written as 8-4-4-4-12.
    private static func hasRun(_ text: Scalars) -> Bool {
        var length = 0
        var digit = false
        for scalar in text {
            guard isAlphanumeric(scalar) || scalar == "+" else {
                length = 0
                digit = false
                continue
            }
            length += 1
            digit = digit || isDigit(scalar)
            if length >= 40 || (length >= 24 && digit) { return true }
        }
        guard text.count >= 36 else { return false }
        return (0...(text.count - 36)).contains { start in
            (0..<36).allSatisfy { offset in
                [8, 13, 18, 23].contains(offset) ? text[start + offset] == "-" : isHex(text[start + offset])
            }
        }
    }

    static func isSecretLike(_ text: String) -> Bool {
        let scalars = Scalars(text.unicodeScalars)
        if hasKey(scalars) || hasRun(scalars) { return true }
        // Keys broken up by "-" or "_" (base64url, grouped hex).
        return text.split(whereSeparator: \.isWhitespace).contains { word in
            let joined = word.filter { $0 != "-" && $0 != "_" }
            if joined.count >= 24, joined.allSatisfy(\.isHexDigit), joined.contains(where: \.isNumber) { return true }
            return joined.count >= 32 && joined.contains(where: \.isUppercase)
                && joined.contains(where: \.isLowercase) && joined.contains(where: \.isNumber)
        }
    }

    /// Whether every character is an ASCII letter, digit or one of `others`.
    static func isPlain(_ text: some StringProtocol, others: String) -> Bool {
        !text.isEmpty && text.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || others.contains($0))
        }
    }

    /// A short name fit to be shown, or nil.
    static func name(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= 64,
              // Also bounds what a cached name can take.
              text.utf8.count <= 192, !text.contains("://"), !text.contains(where: { "=?&@/\\".contains($0) || $0.isNewline }),
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              !isSecretLike(text) else { return nil }
        return text
    }

    /// A package or command name without its version. A URL or a path is not one.
    static func package(_ spec: String?) -> String? {
        /// Starts with a letter or digit.
        func isWord(_ text: Substring) -> Bool {
            isPlain(text, others: "._-") && text.first.map { !"._-".contains($0) } == true
        }
        guard let spec, spec.utf8.count <= 96 else { return nil }
        var rest = spec[...]
        if rest.first == "@" {
            guard let slash = rest.firstIndex(of: "/"), isWord(rest[rest.index(after: rest.startIndex)..<slash])
            else { return nil }
            rest = rest[rest.index(after: slash)...]
        }
        let parts = rest.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard isWord(parts[0]), parts.count == 1 || isPlain(parts[1], others: "._^~-") else { return nil }
        let name = spec.lastIndex(of: "@").flatMap { $0 == spec.startIndex ? nil : String(spec[..<$0]) } ?? spec
        return name.split(separator: "/").contains { isSecretLike(String($0)) } ? nil : name
    }
}

/// What a command line says about a process's task, reduced to the whitelist. Transient: used to
/// identify a process and then dropped.
struct CommandFacts {
    /// The tool that runs the target: "npm", "npx", "uvx", "node", "python" and so on.
    var runner: String?
    var package: String?
    var module: String?
    /// File name of the entry script.
    var script: String?
    /// Absolute path of the entry script, only for matching a configured server.
    var scriptPath: String?
    var npmScript: String?
    var mainClass: String?
    var scheme: String?
    var flags: Set<String> = []
    var chromiumType: String?
    var utility: String?
    var attachedPID: pid_t?

    static let knownTools: Set<String> = ["vite", "next", "nuxt", "astro", "webpack", "webpack-dev-server",
        "react-scripts", "ng", "tsc", "tsserver", "jest", "vitest", "eslint", "prettier", "esbuild", "nodemon",
        "tailwindcss", "playwright", "uvicorn", "gunicorn", "flask", "pytest", "jupyter", "jupyter-lab",
        "jupyter-notebook", "pip", "pip3", "streamlit", "celery"]
    static let javaClasses: Set<String> = ["org.gradle.launcher.daemon.bootstrap.GradleDaemon",
        "org.gradle.wrapper.GradleWrapperMain", "org.jetbrains.kotlin.daemon.KotlinCompileDaemon"]
    private static let matlabFlags: Set<String> = ["-batch", "-engine", "-automation", "-mpasession",
                                                   "-dmlworker", "-nodesktop"]
    private static let chromiumTypes: Set<String> = ["renderer", "gpu-process", "utility", "zygote",
                                                     "crashpad-handler", "broker", "plugin", "ppapi"]
    private static let utilities: Set<String> = ["network.mojom.NetworkService", "audio.mojom.AudioService",
        "storage.mojom.StorageService", "video_capture.mojom.VideoCaptureService", "node.mojom.NodeService"]
    private static let scriptExtensions: Set<String> = ["js", "mjs", "cjs", "ts", "mts", "py", "pyw", "jar"]

    static func parse(executable: String, arguments: [String]) -> Self {
        var facts = Self()
        let executable = executable.lowercased()
        let rest = Array(arguments.dropFirst())
        // npm replaces its argument vector with a title such as "npm run dev".
        if let title = arguments.first, title.hasPrefix("npm ") {
            facts.npm(title.split(separator: " ").dropFirst().map(String.init))
            return facts
        }
        if executable.hasPrefix("python") { facts.python(rest) }
        else if ["node", "bun", "deno"].contains(executable) { facts.javaScript(rest) }
        else if ["npx", "bunx", "uvx", "pipx"].contains(executable) { facts.launcher(executable, rest) }
        else if executable == "uv" { facts.uv(rest) }
        else if executable == "java" { facts.java(rest) }
        else if executable.hasPrefix("matlab") {
            facts.flags = matlabFlags.intersection(rest.map { $0.lowercased() })
        } else if executable == "xcodebuild" {
            facts.scheme = Redaction.name(value(after: "-scheme", in: rest))
        } else if executable == "debugserver" {
            let attach = rest.first { $0.hasPrefix("--attach=") }.map { String($0.dropFirst(9)) }
                ?? value(after: "--attach", in: rest)
            facts.attachedPID = attach.flatMap { pid_t($0) }
        }
        for argument in rest {
            if argument.hasPrefix("--type=") {
                let type = String(argument.dropFirst(7))
                if chromiumTypes.contains(type) { facts.chromiumType = type }
            } else if argument.hasPrefix("--utility-sub-type=") {
                let utility = String(argument.dropFirst(19))
                if utilities.contains(utility) { facts.utility = utility }
            }
        }
        return facts
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }

    /// The first argument that is not an option. An option that is not listed ends the search, as
    /// the word after it could be its value, and that could be anything.
    private static func operand(_ arguments: [String], plain: Set<String>, valued: Set<String>)
    -> (word: String, rest: [String])? {
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if valued.contains(word) { index += 2; continue }
            if word.hasPrefix("-") {
                guard plain.contains(word) || (word.hasPrefix("--") && word.contains("=")) else { return nil }
                index += 1
                continue
            }
            return (word, Array(arguments[(index + 1)...]))
        }
        return nil
    }

    private mutating func entry(_ word: String) {
        let base = (word as NSString).lastPathComponent
        let known = Self.knownTools.contains(base.lowercased())
        if known || Self.scriptExtensions.contains((base as NSString).pathExtension.lowercased()) {
            script = Redaction.name(base)
        }
        if word.hasPrefix("/"), !Redaction.hasKey(word) { scriptPath = word }
        let parts = word.split(separator: "/").map(String.init)
        if let index = parts.lastIndex(of: "node_modules"), index + 1 < parts.count {
            var name = parts[index + 1]
            if name == ".bin" { name = base }
            else if name.hasPrefix("@"), index + 2 < parts.count { name += "/" + parts[index + 2] }
            package = Redaction.package(name)
        } else if script == nil, parts.dropLast().last == "bin" {
            // An installed console script, such as a virtual environment's `bin/some-server`.
            package = Redaction.package(base)
        }
    }

    private mutating func javaScript(_ arguments: [String]) {
        runner = "node"
        guard let found = Self.operand(arguments, plain: ["--no-warnings", "--enable-source-maps",
                                                         "--experimental-strip-types", "--inspect"],
                                       valued: ["-r", "--require", "--import", "--loader"]) else { return }
        switch (found.word as NSString).lastPathComponent {
        case "npm-cli.js", "npm": npm(found.rest)
        case "npx-cli.js", "npx": launcher("npx", found.rest)
        default: entry(found.word)
        }
    }

    private mutating func npm(_ words: [String]) {
        runner = "npm"
        guard let command = words.first else { return }
        let rest = Array(words.dropFirst())
        func key(_ word: String?) -> String? {
            guard let word, word.utf8.count <= 32, Redaction.isPlain(word, others: ":_.-"),
                  !Redaction.isSecretLike(word) else { return nil }
            return word
        }
        switch command {
        case "run", "run-script": npmScript = key(rest.first)
        case "start", "test": npmScript = command
        case "exec", "x":
            package = Redaction.package(Self.operand(rest, plain: ["-y", "--yes", "-q", "--quiet", "--"],
                                                     valued: [])?.word)
        default: break
        }
    }

    private mutating func launcher(_ name: String, _ arguments: [String]) {
        runner = name
        for flag in ["--from", "--package"] {
            if let spec = Self.value(after: flag, in: arguments)
                ?? arguments.first(where: { $0.hasPrefix(flag + "=") }).map({ String($0.dropFirst(flag.count + 1)) }) {
                package = Redaction.package(spec)
                return
            }
        }
        guard let found = Self.operand(arguments, plain: ["-y", "--yes", "-q", "--quiet", "--no-cache",
                                                         "--isolated", "--"], valued: []) else { return }
        package = Redaction.package(found.word)
    }

    private mutating func uv(_ arguments: [String]) {
        runner = "uv"
        guard let first = Self.operand(arguments, plain: ["-q", "--quiet", "--no-cache"],
                                       valued: ["--directory", "--project"]) else { return }
        var rest = first.rest
        if first.word == "tool", rest.first == "run" || rest.first == "uvx" { rest.removeFirst() }
        else if first.word != "run" { return }
        if let spec = Self.value(after: "--from", in: rest) {
            package = Redaction.package(spec)
        } else if let found = Self.operand(rest, plain: ["-q", "--quiet", "--no-cache", "--isolated", "--frozen",
                                                       "--no-sync"],
                                           valued: ["--directory", "--project", "--with", "--python"]) {
            if Self.scriptExtensions.contains((found.word as NSString).pathExtension) { entry(found.word) }
            else { package = Redaction.package(found.word) }
        }
    }

    private mutating func python(_ arguments: [String]) {
        runner = "python"
        let plain: Set<String> = ["-u", "-B", "-I", "-E", "-s", "-S", "-O", "-OO", "-q", "-v", "-b", "-P"]
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if word == "-m" {
                guard index + 1 < arguments.count else { return }
                let name = arguments[index + 1]
                if name.utf8.count <= 64, Redaction.isPlain(name, others: "_."), let first = name.first,
                   first.isLetter || first == "_", !Redaction.isSecretLike(name) {
                    module = name
                }
                return
            }
            if word == "-W" || word == "-X" { index += 2; continue }
            if word.hasPrefix("-") {
                guard plain.contains(word) else { return }
                index += 1
                continue
            }
            entry(word)
            return
        }
    }

    private mutating func java(_ arguments: [String]) {
        runner = "java"
        mainClass = arguments.first(where: Self.javaClasses.contains)
        if let jar = Self.value(after: "-jar", in: arguments),
           (jar as NSString).pathExtension.lowercased() == "jar" {
            script = Redaction.name((jar as NSString).lastPathComponent)
        }
    }
}
