import Darwin
import Foundation

// What the user has told Memory: what not to suggest, and names of their own. The only text Memory
// writes about what runs on this Mac. Engine and storage only: nothing here feeds the interface,
// recommendations, protection or termination, and a name is never read by scoring.

/// What a preference is about: an app by its bundle ID, or a class of task by its detector.
struct PreferenceSubject: Hashable {
    let key: String

    private init(key: String) { self.key = key }

    static func detector(_ detector: Detector) -> Self { Self(key: "detector:" + detector.rawValue) }

    /// nil for anything that is not shaped like a bundle ID.
    static func app(_ bundleID: String) -> Self? {
        guard bundleID.utf8.count <= 155, Redaction.isPlain(bundleID, others: ".-_") else { return nil }
        return Self(key: "app:" + bundleID.lowercased())
    }

    /// A key exactly as one of the above writes it.
    static func stored(_ key: String) -> Self? {
        let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        let subject = parts[0] == "app" ? app(parts[1]) : Detector(rawValue: parts[1]).map(detector)
        return subject?.key == key ? subject : nil
    }
}

struct Preference: Codable, Equatable {
    var never = false
    /// Seconds since 1970.
    var snoozedUntil: Int?
    var dismissals = 0
}

/// The preferences as scoring sees them at one moment. No names: they are never evidence.
struct ScoringPreferences {
    var never: Set<PreferenceSubject> = []
    var snoozed: Set<PreferenceSubject> = []
    var dismissals: [PreferenceSubject: Int] = [:]
    /// false when what was stored cannot be read: something the user ruled out may be unknown.
    var readable = true
}

/// What a custom name is tied to: only what tells one thing from another across restarts, never a
/// PID or a bare process name. A digest, so that no path, command line or identifier is kept.
struct NameKey: Hashable {
    let digest: String

    private init(_ kind: String, _ parts: [String]) {
        digest = Opaque(([kind] + parts).joined(separator: "\0")).hex
    }

    /// The bundle ID alone would carry a name over to another copy or version of the app.
    static func app(_ app: AppIdentity) -> Self { Self("app", [app.bundleID, app.bundlePath]) }

    /// Only for a session a record validates, and whose identifier no other process carries.
    static func session(_ entry: SessionEntry) -> Self? {
        guard entry.identification.value, entry.identification.confidence == .verified,
              let id = entry.sessionID else { return nil }
        return Self("session", [id.hex])
    }

    /// A program run by a language runtime: the same command line in the same folder. Read afresh.
    /// nil when the command line does not say what it runs, could not be read whole or holds
    /// something like a key, and for Claude Code and Codex, many of which run alike.
    static func command(_ record: ProcessRecord,
                        environment: IdentityEngine.Environment = IdentityEngine.Environment()) -> Self? {
        let pid = record.identity.pid
        let executable = record.executableName
        guard let path = record.path, IdentityRules.isRuntime(executable) else { return nil }
        let limit = 256
        let arguments = environment.arguments(pid, limit)
        let folder = environment.workingDirectory(pid)
        // Both were looked up by PID, so they count only if the PID has not changed hands.
        guard environment.identity(pid) == record.identity, let folder, !folder.isEmpty,
              !arguments.isEmpty, arguments.count < limit,
              arguments.allSatisfy({
                  $0.utf8.count < 2_048 && !($0.hasPrefix("/") ? Redaction.hasKey($0) : Redaction.isSecretLike($0))
              }) else { return nil }
        let facts = CommandFacts.parse(executable: executable, arguments: arguments)
        let runs = [facts.script, facts.scriptPath, facts.module, facts.package, facts.npmScript, facts.mainClass]
            .compactMap { $0?.lowercased() }
        let agents: Set = ["@anthropic-ai/claude-code", "@openai/codex", "claude", "codex"]
        guard !runs.isEmpty, agents.isDisjoint(with: runs) else { return nil }
        return Self("command", [path, folder] + arguments)
    }
}

/// One small file in a folder of its own. Every answer is checked against the disk, and every change
/// is read, applied and written while holding a lock on that folder, through the folder itself, so
/// that no copy held here can undo another's. A file that cannot be read, or one that was there and
/// is gone, is never written over: only a confirmed `reset(.all)` ends that.
final class PreferenceStore: @unchecked Sendable {
    enum Failure: Error { case unreadable, full, busy, unconfirmed }
    /// What can be started over. Dismissal counts go with the snoozes: both say "not now".
    enum Reset { case names, neverSuggest, snoozes, all }
    /// Points between two looks at the disk, for a test to step into.
    enum Moment { case read, rename }

    static let limit = 500
    static let dismissalLimit = 1_000
    static let nameLength = 64
    private static let fileLimit = 1_048_576
    private static let version = 1
    static var defaultFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/local.maligunes.Memory/preferences.json")
    }

    /// Everything that is ever written.
    private struct Contents: Codable, Equatable {
        var version = 1
        var preferences: [String: Preference] = [:]
        /// By `NameKey` digest.
        var names: [String: String] = [:]

        /// Changes every preference and drops those left with nothing to say.
        mutating func changeAll(_ body: (inout Preference) -> Void) {
            preferences = preferences.compactMapValues {
                var preference = $0
                body(&preference)
                return preference == Preference() ? nil : preference
            }
        }
    }

    /// Tells whether a file is still the one that was read.
    private struct Stamp: Equatable {
        let values: [Int]

        init(_ info: stat) {
            values = [Int(info.st_dev), Int(truncatingIfNeeded: info.st_ino), Int(info.st_size),
                      info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec,
                      info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }

    private let lock = NSLock()
    private let folder: String
    private let name: String
    /// Empty and never opened again: it only says that a store is, or was about to be, written here.
    private var keptName: String { name + ".kept" }
    private var temporary: String { name + ".tmp" }
    private let moment: (Moment) -> Void
    private let sync: (Int32) -> Bool
    /// The last that could be understood; it keeps ruling things out while `usable` is false.
    private var contents = Contents()
    private var usable = true
    private var stamp: Stamp?
    /// A file has been here.
    private var seen = false
    private var parsed = 0

    init(file: URL, at moment: @escaping (Moment) -> Void = { _ in },
         sync: @escaping (Int32) -> Bool = PreferenceStore.toDisk) {
        folder = file.deletingLastPathComponent().path
        name = file.lastPathComponent
        self.moment = moment
        self.sync = sync
        refresh()
    }

    /// `fsync` alone leaves data in the drive's cache on macOS.
    static func toDisk(_ file: Int32) -> Bool {
        if fcntl(file, F_FULLFSYNC) == 0 { return true }
        // Not offered by every file system.
        return [ENOTSUP, EINVAL, ENOTTY].contains(errno) && fsync(file) == 0
    }

    private func persist(_ file: Int32) throws {
        guard sync(file) else { throw Self.systemError() }
    }

    /// How many times the file has been read and parsed.
    var parses: Int { locked { parsed } }

    private static func clean(_ name: String?) -> String? {
        let unwanted = CharacterSet.controlCharacters.union(.newlines)
        let line = String(String.UnicodeScalarView((name ?? "").unicodeScalars.filter { !unwanted.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        let kept = String(String.UnicodeScalarView(line.unicodeScalars.prefix(nameLength)))
            .trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? nil : kept
    }

    private static func isValid(_ contents: Contents) -> Bool {
        contents.version == version && contents.preferences.count <= limit && contents.names.count <= limit
            && contents.preferences.allSatisfy {
                PreferenceSubject.stored($0.key) != nil && 0...dismissalLimit ~= $0.value.dismissals
            }
            && contents.names.allSatisfy {
                $0.key.utf8.count == 64 && $0.key.allSatisfy(\.isHexDigit) && clean($0.value) == $0.value
            }
    }

    private static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // MARK: Reading

    private func fail() {
        usable = false
        stamp = nil
    }

    /// Brings what is held up to date, from the locked folder when there is one. The file is parsed
    /// again only when it has changed.
    private func refresh(in held: Int32? = nil, force: Bool = false) {
        let directory = held ?? open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno != ENOENT { return fail() }
        defer { if held == nil, directory >= 0 { close(directory) } }
        var info = stat()
        var missing = true, marked = false
        if directory >= 0 {
            // The file first: a writer makes its mark before the file appears. Only "no such entry"
            // means that either is not there.
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { missing = false }
            else if errno != ENOENT { return fail() }
            var mark = stat()
            if fstatat(directory, keptName, &mark, AT_SYMLINK_NOFOLLOW) == 0 { marked = true }
            else if errno != ENOENT { return fail() }
        }
        if missing {
            stamp = nil
            usable = !marked && !seen
            if usable { contents = Contents() }
            return
        }
        seen = true
        // Every store is written after its mark, so one without it is not as it was left.
        guard marked else { return fail() }
        if !force, Stamp(info) == stamp { return }
        fail()
        // Read again if the file changed underneath; given up on if it keeps changing.
        for _ in 0..<3 where load(directory) { return }
    }

    /// false when the path did not lead to the same file before and after reading it.
    private func load(_ directory: Int32) -> Bool {
        // Refused for a link put in the file's place.
        let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return true }
        defer { close(file) }
        var opened = stat()
        guard fstat(file, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_size <= Self.fileLimit else { return true }
        var data = Data(count: Int(opened.st_size))
        let size = data.count
        let count = data.withUnsafeMutableBytes { buffer in buffer.baseAddress.map { read(file, $0, size) } ?? 0 }
        guard count == size else { return false }
        moment(.read)
        var after = stat()
        guard fstatat(directory, name, &after, AT_SYMLINK_NOFOLLOW) == 0, Stamp(after) == Stamp(opened) else {
            return false
        }
        stamp = Stamp(opened)
        parsed += 1
        guard let found = try? JSONDecoder().decode(Contents.self, from: data), Self.isValid(found) else {
            return true
        }
        contents = found
        usable = true
        return true
    }

    private func locked<Value>(_ body: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// false while what is on disk is unknown: it cannot be read, or it has gone.
    var readable: Bool {
        locked {
            refresh()
            return usable
        }
    }

    func preference(_ subject: PreferenceSubject) -> Preference {
        locked {
            refresh()
            return contents.preferences[subject.key] ?? Preference()
        }
    }

    func name(for key: NameKey) -> String? {
        locked {
            refresh()
            return contents.names[key.digest]
        }
    }

    func scoring(at date: Date = Date()) -> ScoringPreferences {
        locked {
            refresh()
            var result = ScoringPreferences(readable: usable)
            for (key, preference) in contents.preferences {
                guard let subject = PreferenceSubject.stored(key) else { continue }
                if preference.never { result.never.insert(subject) }
                if let until = preference.snoozedUntil, Double(until) > date.timeIntervalSince1970 {
                    result.snoozed.insert(subject)
                }
                if preference.dismissals > 0 { result.dismissals[subject] = preference.dismissals }
            }
            return result
        }
    }

    // MARK: Writing

    func setNeverSuggest(_ never: Bool, _ subject: PreferenceSubject) throws {
        try update(subject) { $0.never = never }
    }

    /// nil, a moment that has passed or one that is no date ends the snooze.
    func snooze(_ subject: PreferenceSubject, until: Date?, now: Date = Date()) throws {
        let seconds = until.flatMap { date -> Int? in
            let value = date.timeIntervalSince1970
            return value.isFinite && date > now && value < 1e11 ? Int(value.rounded(.up)) : nil
        }
        try update(subject) { $0.snoozedUntil = seconds }
    }

    func recordDismissal(_ subject: PreferenceSubject) throws {
        try update(subject) { $0.dismissals = min($0.dismissals + 1, Self.dismissalLimit) }
    }

    /// Back to as if nothing had been said about it.
    func forget(_ subject: PreferenceSubject) throws {
        try update(subject) { $0 = Preference() }
    }

    /// Nothing but blanks removes the name.
    func setName(_ name: String?, for key: NameKey) throws {
        try change { $0.names[key.digest] = Self.clean(name) }
    }

    /// `confirmed` is the user's explicit yes; without it no "never suggest" is dropped this way.
    /// Only `.all` starts over a store that cannot be read, with an empty one.
    func reset(_ what: Reset, confirmed: Bool = false) throws {
        guard confirmed || (what != .neverSuggest && what != .all) else { throw Failure.unconfirmed }
        switch what {
        case .names: try change { $0.names = [:] }
        case .neverSuggest: try change { $0.changeAll { $0.never = false } }
        case .snoozes:
            try change {
                $0.changeAll {
                    $0.snoozedUntil = nil
                    $0.dismissals = 0
                }
            }
        case .all:
            try locked {
                try exclusively { try store(Contents(), in: $0) }
            }
        }
    }

    private func update(_ subject: PreferenceSubject, _ body: (inout Preference) -> Void) throws {
        try change { contents in
            var preference = contents.preferences[subject.key] ?? Preference()
            body(&preference)
            contents.preferences[subject.key] = preference == Preference() ? nil : preference
        }
    }

    /// The store's folder, made if need be: a real folder of the user's, closed to everyone else.
    private func ownFolder() throws -> Int32 {
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        // The folder, and whatever above it has to be made with it.
        var entries = [folder]
        while let last = entries.last, parent(last).count > 1, !FileManager.default.fileExists(atPath: parent(last)) {
            entries.append(parent(last))
        }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // A new folder lasts only once the one it is listed in is on disk.
        for entry in entries.reversed() {
            let above = open(parent(entry), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard above >= 0 else { throw Self.systemError() }
            defer { close(above) }
            try persist(above)
        }
        let directory = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.unreadable }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 || fchmod(directory, 0o700) == 0 else {
            close(directory)
            throw Failure.unreadable
        }
        return directory
    }

    /// Whether the folder's path still leads to the one that is open and locked.
    private func isAtPath(_ directory: Int32) -> Bool {
        var held = stat(), found = stat()
        return fstat(directory, &held) == 0 && lstat(folder, &found) == 0
            && held.st_dev == found.st_dev && held.st_ino == found.st_ino
    }

    /// Runs `body` with no other writer, in this process or another, about. The folder is the lock,
    /// so the lock and the data cannot part.
    private func exclusively(_ body: (_ directory: Int32) throws -> Void) throws {
        let directory = try ownFolder()
        // Closing it gives the lock back.
        defer { close(directory) }
        var tries = 0
        while flock(directory, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, tries < 200 else { throw Failure.busy }
            tries += 1
            usleep(10_000)
        }
        guard isAtPath(directory) else { throw Failure.unreadable }
        try body(directory)
    }

    /// Applied to what is on disk at that moment, and held here only once it has been written.
    private func change(_ body: (inout Contents) -> Void) throws {
        try locked {
            refresh()
            var wanted = contents
            body(&wanted)
            // Nothing to say and nothing ever written: not even a folder is made. A store that exists
            // is written again, as an earlier write of it may have failed to last.
            if usable, !seen, wanted == contents { return }
            try exclusively { directory in
                refresh(in: directory, force: true)
                guard usable else { throw Failure.unreadable }
                var next = contents
                body(&next)
                guard next.preferences.count <= Self.limit, next.names.count <= Self.limit else { throw Failure.full }
                try store(next, in: directory)
            }
        }
    }

    /// The mark is made to last before any store is published, so that no interruption can leave one
    /// whose loss goes unnoticed. A mark without a store reads as unknown until `reset`.
    private func keepMark(in directory: Int32) throws {
        // Exclusive creation follows no link and changes nothing that is already there.
        let mark = openat(directory, keptName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if mark < 0 {
            guard errno == EEXIST else { throw Self.systemError() }
        } else {
            defer { close(mark) }
            try persist(mark)
        }
        try persist(directory)
    }

    /// Writes a new file, private from the moment it exists, and renames it over the old one. Only
    /// the holder of the lock uses the temporary name; a link left there is removed, never followed.
    private func store(_ next: Contents, in directory: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(next)
        try keepMark(in: directory)
        unlinkat(directory, temporary, 0)
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.systemError() }
        defer { close(file) }
        do {
            guard fchmod(file, 0o600) == 0,
                  data.withUnsafeBytes({ write(file, $0.baseAddress, $0.count) == $0.count }) else {
                throw Self.systemError()
            }
            try persist(file)
            moment(.rename)
            guard isAtPath(directory) else { throw Failure.unreadable }
            guard renameat(directory, temporary, directory, name) == 0 else { throw Self.systemError() }
        } catch {
            unlinkat(directory, temporary, 0)
            throw error
        }
        // Published from here on; a failure means it may not last, or is not where it is looked for.
        stamp = nil
        seen = true
        try persist(directory)
        guard isAtPath(directory) else { throw Failure.unreadable }
        var info = stat()
        stamp = fstat(file, &info) == 0 ? Stamp(info) : nil
        contents = next
        usable = true
    }
}
