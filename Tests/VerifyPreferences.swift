import Foundation

/// Every store here lives in its own temporary folder; the user's own file is never named.
extension Verify {
    private static func failure(of body: () throws -> Void) -> PreferenceStore.Failure? {
        do { try body() } catch { return error as? PreferenceStore.Failure }
        return nil
    }

    private static func appIdentity(_ path: String, bundleID: String = "local.test.editor", pid: pid_t = 10) -> AppIdentity {
        AppIdentity(process: ProcessIdentity(pid: pid, uid: getuid(), startSeconds: 1_000, startMicros: 0),
                    bundleID: bundleID, bundlePath: path, executablePath: path + "/Contents/MacOS/App",
                    launchDate: Date(timeIntervalSince1970: 1_000))
    }

    static func preferenceStoreTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("store/preferences.json")
        func text() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
        func put(_ content: String) throws {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file, atomically: true, encoding: .utf8)
        }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let editor = PreferenceSubject.app("local.test.Editor")!
        let runtimes = PreferenceSubject.detector(.runtime)

        let store = PreferenceStore(file: file)
        try check(store.readable && store.preference(editor) == Preference() && !manager.fileExists(atPath: root.path),
                  "a missing store is empty and reading creates nothing")

        try store.setNeverSuggest(true, editor)
        try store.snooze(runtimes, until: now + 3_600, now: now)
        try store.recordDismissal(runtimes)
        let key = NameKey.app(appIdentity("/Applications/Editor.app"))
        try store.setName("  Tez\neditörü \u{0007} ", for: key)
        let again = PreferenceStore(file: file)
        try check(again.preference(editor).never && again.preference(runtimes).dismissals == 1
                    && again.scoring(at: now).snoozed == [runtimes] && again.name(for: key) == "Tezeditörü",
                  "preferences and names are kept across launches, names as one plain line")

        let object = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any] ?? [:]
        let entries = object["preferences"] as? [String: [String: Any]] ?? [:]
        let mode = (try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        try check(Set(object.keys) == ["version", "preferences", "names"]
                    && Set(entries.keys) == ["app:local.test.editor", "detector:runtime"]
                    && entries.values.allSatisfy { Set($0.keys).isSubset(of: ["never", "snoozedUntil", "dismissals"]) }
                    && (object["names"] as? [String: String]).map { Array($0.keys) } == [key.digest]
                    && !text().contains("Editor.app") && mode == 0o600,
                  "only the schema's fields are stored, a name under a digest, in a private file")

        try check(again.scoring(at: now + 3_600).snoozed.isEmpty && again.scoring(at: now + 3_599).snoozed == [runtimes],
                  "a snooze ends at its moment")
        try again.snooze(editor, until: now - 1, now: now)
        try again.snooze(editor, until: Date(timeIntervalSince1970: .nan), now: now)
        try again.snooze(editor, until: Date(timeIntervalSince1970: 1e300), now: now)
        try again.snooze(editor, until: Date(timeIntervalSince1970: .infinity), now: now)
        try check(again.preference(editor).snoozedUntil == nil,
                  "a moment that has passed or is no date does not snooze")
        for _ in 0..<1_005 { try again.recordDismissal(runtimes) }
        try check(again.preference(runtimes).dismissals == PreferenceStore.dismissalLimit, "dismissals are bounded")

        try check(PreferenceSubject.app("") == nil && PreferenceSubject.app("/Applications/X.app") == nil
                    && PreferenceSubject.app("a b") == nil
                    && PreferenceSubject.app(String(repeating: "a", count: 156)) == nil
                    && PreferenceSubject.stored("detector:shell") == nil && PreferenceSubject.stored("path:/x") == nil
                    && PreferenceSubject.stored("app:A.B") == nil && PreferenceSubject.stored(runtimes.key) == runtimes,
                  "only a bundle ID or a known detector class can be a subject")

        try again.forget(runtimes)
        try again.setNeverSuggest(false, editor)
        let cleared = PreferenceStore(file: file)
        try check(cleared.preference(runtimes) == Preference() && cleared.preference(editor) == Preference()
                    && !text().contains("runtime") && !text().contains("local.test.editor"),
                  "a preference taken back leaves nothing behind")

        try cleared.setName(String(repeating: "ş", count: 100), for: key)
        try check(cleared.name(for: key)?.unicodeScalars.count == PreferenceStore.nameLength,
                  "a name is of bounded length")
        try cleared.setName(" \n ", for: key)
        try check(cleared.name(for: key) == nil && !text().contains(key.digest), "a blank name removes it")

        try cleared.reset(.all, confirmed: true)
        for index in 0..<PreferenceStore.limit {
            try cleared.setName("ad \(index)", for: NameKey.app(appIdentity("/Applications/\(index).app")))
        }
        let full = text()
        try check(failure { try cleared.setName("bir fazlası", for: key) } == .full && text() == full
                    && cleared.name(for: key) == nil && PreferenceStore(file: file).readable,
                  "a full store refuses and stays as it was, and still reads")

        let damaged: [(String, String)] = [
            ("not JSON", "{ bozuk"), ("another shape", "[1,2]"),
            ("an older version", #"{"version":0,"preferences":{},"names":{}}"#),
            ("a newer version", #"{"version":2,"something":"else"}"#),
            ("a field missing", #"{"version":1,"preferences":{}}"#),
            ("an unknown subject", #"{"version":1,"preferences":{"path:/x":{"never":true,"dismissals":0}},"names":{}}"#),
            ("a negative count",
             #"{"version":1,"preferences":{"detector:runtime":{"never":false,"dismissals":-1}},"names":{}}"#),
            ("a name under no digest", #"{"version":1,"preferences":{},"names":{"claude":"x"}}"#)
        ]
        for (what, content) in damaged {
            try put(content)
            let broken = PreferenceStore(file: file)
            try check(!broken.readable && !broken.scoring().readable && broken.scoring().never.isEmpty
                        && failure { try broken.setNeverSuggest(true, editor) } == .unreadable
                        && failure { try broken.setName("x", for: key) } == .unreadable && text() == content,
                      "\(what): read as unknown, and never written over")
        }
        let broken = PreferenceStore(file: file)
        try broken.reset(.all, confirmed: true)
        try check(broken.readable && broken.scoring().never.isEmpty && PreferenceStore(file: file).readable,
                  "reset ends an unreadable store")

        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        let folder = PreferenceStore(file: file)
        var resetFailed = false
        do { try folder.reset(.all, confirmed: true) } catch { resetFailed = true }
        try check(!folder.readable && resetFailed && manager.fileExists(atPath: file.path),
                  "a folder in the file's place reads as unknown and is not deleted by reset")
    }

    /// Two copies of the store, as two processes would hold, never undo one another.
    static func preferenceResetTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("store/preferences.json")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let editor = PreferenceSubject.app("local.test.editor")!
        let runtimes = PreferenceSubject.detector(.runtime)
        let key = NameKey.app(appIdentity("/Applications/Editor.app"))
        let store = PreferenceStore(file: file)
        func fill() throws {
            try store.setNeverSuggest(true, editor)
            try store.snooze(editor, until: now + 60, now: now)
            try store.snooze(runtimes, until: now + 60, now: now)
            try store.recordDismissal(runtimes)
            try store.setName("Tez", for: key)
        }
        func held() -> [Bool] {
            let kept = PreferenceStore(file: file)
            return [kept.name(for: key) != nil, kept.preference(editor).never,
                    kept.preference(editor).snoozedUntil != nil || kept.preference(runtimes).snoozedUntil != nil,
                    kept.preference(runtimes).dismissals > 0]
        }

        try fill()
        try check(failure { try store.reset(.neverSuggest) } == .unconfirmed
                    && failure { try store.reset(.all) } == .unconfirmed && held() == [true, true, true, true],
                  "nothing that drops a never-suggest is reset without a confirmation")
        let before = store.scoring(at: now)
        try store.reset(.names)
        let after = store.scoring(at: now)
        try check(held() == [false, true, true, true] && after.never == before.never
                    && after.snoozed == before.snoozed && after.dismissals == before.dismissals,
                  "resetting names leaves the rest, and what scoring sees is the same without them")
        try fill()
        try store.reset(.snoozes)
        try check(held() == [true, true, false, false] && store.preference(runtimes) == Preference(),
                  "resetting snoozes takes the dismissal counts with it and nothing else")
        try fill()
        try store.reset(.neverSuggest, confirmed: true)
        try check(held() == [true, false, true, true], "a confirmed never-suggest reset keeps the rest")
        try fill()
        try store.reset(.all, confirmed: true)
        try check(held() == [false, false, false, false], "a confirmed reset of all empties the store")

        try "not a store".write(to: file, atomically: true, encoding: .utf8)
        let broken = PreferenceStore(file: file)
        try check(failure { try broken.reset(.names) } == .unreadable
                    && failure { try broken.reset(.snoozes) } == .unreadable
                    && failure { try broken.reset(.neverSuggest, confirmed: true) } == .unreadable
                    && failure { try broken.reset(.all) } == .unconfirmed
                    && (try? String(contentsOf: file, encoding: .utf8)) == "not a store",
                  "an unreadable store takes no partial or unconfirmed reset")
        try broken.reset(.all, confirmed: true)
        try check(broken.readable, "only a confirmed reset of all starts it over")

        let untouched = root.appendingPathComponent("never/preferences.json")
        let empty = PreferenceStore(file: untouched)
        try empty.reset(.names)
        try empty.reset(.snoozes)
        try empty.reset(.neverSuggest, confirmed: true)
        try check(!manager.fileExists(atPath: untouched.deletingLastPathComponent().path),
                  "a partial reset of a store never written makes nothing")
    }

    static func preferenceConcurrencyTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let editor = PreferenceSubject.app("local.test.editor")!
        let runtimes = PreferenceSubject.detector(.runtime)
        func key(_ index: Int) -> NameKey { NameKey.app(appIdentity("/Applications/\(index).app")) }

        let older = PreferenceStore(file: file)
        let other = PreferenceStore(file: file)
        try other.setNeverSuggest(true, editor)
        try check(older.scoring().never == [editor], "a change made elsewhere is seen before scoring")
        let stale = PreferenceStore(file: file)
        try other.setNeverSuggest(true, runtimes)
        try stale.setName("ad", for: key(0))
        try stale.forget(.detector(.docker))
        let merged = PreferenceStore(file: file)
        try check(merged.scoring().never == [editor, runtimes] && merged.name(for: key(0)) == "ad",
                  "an older copy writes on top of what is there, not of what it read")

        let failures = NSLock()
        var failed = 0
        DispatchQueue.concurrentPerform(iterations: 8) { writer in
            let store = PreferenceStore(file: file)
            for index in 0..<5 {
                do { try store.setName("ad", for: key(100 + writer * 5 + index)) } catch {
                    failures.lock()
                    failed += 1
                    failures.unlock()
                }
            }
        }
        let after = PreferenceStore(file: file)
        try check(failed == 0 && (100..<140).allSatisfy { after.name(for: key($0)) == "ad" }
                    && after.scoring().never == [editor, runtimes],
                  "writers at the same moment lose nothing")
    }

    /// What happens to the file after a store has read it.
    static func preferenceRevalidationTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let editor = PreferenceSubject.app("local.test.editor")!
        let other = PreferenceSubject.app("local.test.other")!
        func refuses(_ store: PreferenceStore) -> Bool {
            failure { try store.setNeverSuggest(true, other) } == .unreadable
        }

        let store = PreferenceStore(file: file)
        try store.setNeverSuggest(true, editor)
        let parses = store.parses
        for _ in 0..<20 { _ = store.scoring() }
        try check(store.parses == parses, "an unchanged file is not parsed again")
        let good = try Data(contentsOf: file)

        try Data("{ bozuk".utf8).write(to: file)
        var seen = store.scoring()
        try check(!seen.readable && seen.never == [editor] && refuses(store)
                    && (try? Data(contentsOf: file)) == Data("{ bozuk".utf8),
                  "a file damaged later fails closed, keeps what was ruled out and is not written over")
        try good.write(to: file)
        try check(store.scoring().readable, "and is read again once it is whole")

        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        seen = store.scoring()
        let unopened = !seen.readable && refuses(store)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try check(unopened && store.scoring().readable, "a file that cannot be opened fails closed")

        try manager.removeItem(at: file)
        let fresh = PreferenceStore(file: file)
        try check(!store.scoring().readable && !fresh.readable && !fresh.scoring().readable
                    && refuses(store) && refuses(fresh) && !manager.fileExists(atPath: file.path),
                  "a file that was there and is gone is unknown, to a new store as well")
        try fresh.reset(.all, confirmed: true)
        try check(fresh.readable && store.readable && store.scoring().never.isEmpty
                    && manager.fileExists(atPath: file.path)
                    && PreferenceStore(file: file).readable,
                  "a reset writes an empty store, which the others read")

        try good.write(to: file)
        let reader = PreferenceStore(file: file)
        try manager.removeItem(at: file)
        try manager.removeItem(at: file.appendingPathExtension("kept"))
        try check(!reader.readable && refuses(reader), "a file this store has seen is missed without the mark")

        try fresh.reset(.all, confirmed: true)
        try fresh.setNeverSuggest(true, editor)
        let whole = try Data(contentsOf: file)
        try manager.removeItem(at: file.appendingPathExtension("kept"))
        let unmarked = PreferenceStore(file: file)
        try check(!unmarked.readable && !fresh.readable && fresh.scoring().never == [editor]
                    && refuses(unmarked) && refuses(fresh) && (try? Data(contentsOf: file)) == whole,
                  "a store without its mark is unknown and is not written over")
        try unmarked.reset(.all, confirmed: true)
        try check(unmarked.readable && manager.fileExists(atPath: file.appendingPathExtension("kept").path),
                  "and a reset marks it again")
    }

    /// Where and how the file is written.
    static func preferenceFileSafetyTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent("store")
        let file = folder.appendingPathComponent("preferences.json")
        let elsewhere = root.appendingPathComponent("elsewhere")
        let victim = elsewhere.appendingPathComponent("victim")
        let editor = PreferenceSubject.app("local.test.editor")!
        func mode(_ url: URL) -> Int? {
            (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
        }
        func refused(_ store: PreferenceStore) -> Bool {
            do { try store.setNeverSuggest(true, editor) } catch { return true }
            return false
        }
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("dokunma".utf8).write(to: victim)
        func untouched() -> Bool {
            (try? Data(contentsOf: victim)) == Data("dokunma".utf8)
                && (try? manager.contentsOfDirectory(atPath: elsewhere.path)) == ["victim"]
        }

        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o777], ofItemAtPath: folder.path)
        try manager.createSymbolicLink(at: file.appendingPathExtension("tmp"), withDestinationURL: victim)
        let previous = umask(0)
        defer { umask(previous) }
        try PreferenceStore(file: file).setNeverSuggest(true, editor)
        try check(mode(file) == 0o600 && mode(file.appendingPathExtension("kept")) == 0o600 && mode(folder) == 0o700
                    && untouched() && !manager.fileExists(atPath: file.appendingPathExtension("tmp").path),
                  "files are private whatever the mask, the folder is closed, a planted link is not followed")

        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: victim)
        let linked = PreferenceStore(file: file)
        try check(!linked.readable && refused(linked) && untouched(), "a link for a file is neither read nor written through")

        try manager.removeItem(at: folder)
        try manager.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        let redirected = PreferenceStore(file: file)
        var resetRefused = false
        do { try redirected.reset(.all, confirmed: true) } catch { resetRefused = true }
        try check(!redirected.readable && refused(redirected) && resetRefused && untouched(),
                  "a link for a folder is neither read nor written through")

        // The mark as a link of either kind to another file: nothing there is touched.
        for hard in [false, true] {
            try manager.removeItem(at: folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let kept = file.appendingPathExtension("kept")
            if hard { try manager.linkItem(at: victim, to: kept) }
            else { try manager.createSymbolicLink(at: kept, withDestinationURL: victim) }
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: victim.path)
            // With a mark and no file the store is unknown, so it takes a reset.
            let marked = PreferenceStore(file: file)
            let unknown = !marked.readable && refused(marked)
            try marked.reset(.all, confirmed: true)
            try marked.setNeverSuggest(true, editor)
            try check(unknown && marked.readable && (try? Data(contentsOf: victim)) == Data("dokunma".utf8)
                        && mode(victim) == 0o644,
                      "a \(hard ? "hard" : "symbolic") link in the mark's place changes nothing elsewhere")
        }

        // The data file as a hard link: a write replaces the name, not what it shares.
        try manager.removeItem(at: folder)
        let linkedStore = PreferenceStore(file: file)
        try linkedStore.reset(.all, confirmed: true)
        let twin = elsewhere.appendingPathComponent("twin")
        try manager.linkItem(at: file, to: twin)
        let before = try Data(contentsOf: twin)
        try linkedStore.setNeverSuggest(true, editor)
        try check((try? Data(contentsOf: twin)) == before && (try? Data(contentsOf: file)) != before,
                  "a second link to the file keeps what it had")
    }

    /// What has reached the disk, in order, and what a failure to get there does.
    static func preferenceDurabilityTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent("store")
        let file = folder.appendingPathComponent("preferences.json")
        let editor = PreferenceSubject.app("local.test.editor")!
        let other = PreferenceSubject.app("local.test.other")!

        var log: [String] = []
        /// The nth sync from now fails.
        var failing: Int?
        func store() -> PreferenceStore {
            PreferenceStore(file: file, at: { if $0 == .rename { log.append("rename") } }, sync: { descriptor in
                var info = stat(), own = stat()
                guard fstat(descriptor, &info) == 0 else { return false }
                let isStore = stat(folder.path, &own) == 0 && own.st_ino == info.st_ino
                log.append(info.st_mode & S_IFMT != S_IFDIR ? "file" : isStore ? "folder" : "above")
                if let left = failing {
                    failing = left > 1 ? left - 1 : nil
                    if left == 1 {
                        errno = EIO
                        return false
                    }
                }
                return PreferenceStore.toDisk(descriptor)
            })
        }
        let written = store()
        try written.setNeverSuggest(true, editor)
        try check(log == ["above", "above", "file", "folder", "file", "rename", "folder"],
                  "new folders, then the mark, then the file are on disk before the rename, the folder after it")

        log = []
        try written.setNeverSuggest(true, editor)
        try check(log == ["above", "folder", "file", "rename", "folder"],
                  "a store that exists is written again even for no change")

        let original = try Data(contentsOf: file)
        for (nth, what) in [(1, "the folder's parent"), (2, "the mark's folder"), (3, "the new file")] {
            log = []
            failing = nth
            var failed = false
            do { try written.setNeverSuggest(true, other) } catch { failed = true }
            try check(failed && !log.contains("rename") && (try? Data(contentsOf: file)) == original
                        && !manager.fileExists(atPath: file.appendingPathExtension("tmp").path),
                      "\(what) not reaching the disk fails the write before anything is published")
        }

        log = []
        failing = 4
        var failed = false
        do { try written.setNeverSuggest(true, other) } catch { failed = true }
        try check(failed && log.last == "folder" && log.contains("rename")
                    && written.scoring().never == [editor, other],
                  "the folder not reaching the disk after the rename fails the write, and the disk is read")
        log = []
        try written.setNeverSuggest(true, other)
        try check(log.contains("rename") && log.last == "folder", "and trying again writes it again")

        // Moved between the last check and the report of success.
        var armed = true
        let moved = root.appendingPathComponent("moved")
        var renamed = false
        let late = PreferenceStore(file: file, at: { if $0 == .rename { renamed = true } }, sync: { descriptor in
            if renamed, armed {
                armed = false
                try? manager.moveItem(at: folder, to: moved)
            }
            return PreferenceStore.toDisk(descriptor)
        })
        try check(failure { try late.setNeverSuggest(false, other) } == .unreadable && !armed && !late.readable,
                  "a folder moved while a write is published does not count as written")
    }

    /// The folder is the lock, and nothing done around a write lets it undo another's.
    static func preferenceLockTests() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("memory-preferences-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent("store")
        let file = folder.appendingPathComponent("preferences.json")
        let moved = root.appendingPathComponent("moved")
        let editor = PreferenceSubject.app("local.test.editor")!
        let other = PreferenceSubject.app("local.test.other")!

        let store = PreferenceStore(file: file)
        try store.setNeverSuggest(true, editor)
        let original = try Data(contentsOf: file)

        let holder = open(folder.path, O_RDONLY | O_DIRECTORY)
        let held = holder >= 0 && flock(holder, LOCK_EX) == 0
        let waited = failure { try store.setNeverSuggest(true, other) }
        close(holder)
        try check(held && waited == .busy && (try? Data(contentsOf: file)) == original,
                  "a writer waits for the folder's lock and then gives up without writing")

        // Between reading and renaming, the folder is taken away and another made in its place.
        var swap = true
        let replaced = PreferenceStore(file: file, at: { moment in
            guard moment == .rename, swap else { return }
            swap = false
            try? manager.moveItem(at: folder, to: moved)
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? original.write(to: file)
        })
        try check(failure { try replaced.setNeverSuggest(true, other) } == .unreadable && !swap
                    && (try? Data(contentsOf: file)) == original
                    && (try? Data(contentsOf: moved.appendingPathComponent("preferences.json"))) == original
                    && (try? manager.contentsOfDirectory(atPath: folder.path)) == ["preferences.json"],
                  "a folder replaced during a write stops it, and neither copy is changed")

        // The folder made above holds a store with no mark.
        try PreferenceStore(file: file).reset(.all, confirmed: true)
        var remove = true
        let removed = PreferenceStore(file: file, at: { moment in
            guard moment == .rename, remove else { return }
            remove = false
            try? manager.removeItem(at: folder)
        })
        var refusedRemoved = false
        do { try removed.setNeverSuggest(true, other) } catch { refusedRemoved = true }
        try check(refusedRemoved && !remove && !removed.readable && !manager.fileExists(atPath: file.path),
                  "a folder removed during a write stops it")

        // The first write is cut off at the last moment: the mark is already there.
        try? manager.removeItem(at: folder)
        var markedFirst = false
        let cut = PreferenceStore(file: file, at: { moment in
            guard moment == .rename else { return }
            markedFirst = manager.fileExists(atPath: file.appendingPathExtension("kept").path)
                && !manager.fileExists(atPath: file.path)
            try? manager.removeItem(at: file.appendingPathExtension("tmp"))
        })
        var interrupted = false
        do { try cut.setNeverSuggest(true, editor) } catch { interrupted = true }
        let afterwards = PreferenceStore(file: file)
        try check(markedFirst && interrupted && !manager.fileExists(atPath: file.path) && !afterwards.readable
                    && failure { try afterwards.setNeverSuggest(true, editor) } == .unreadable,
                  "the mark is there before the first store, and a mark without a store is unknown")

        // A name so long that the store fits in the folder and its mark does not.
        let long = folder.appendingPathComponent(String(repeating: "a", count: 251))
        var published = false
        let unmarkable = PreferenceStore(file: long, at: { if $0 == .rename { published = true } })
        var cancelled = false
        do { try unmarkable.reset(.all, confirmed: true) } catch { cancelled = true }
        try check(cancelled && !published && !manager.fileExists(atPath: long.path),
                  "a mark that cannot be made cancels the write")
        // Asking for that mark fails too, with something other than "no such entry".
        let unasked = !unmarkable.readable && failure { try unmarkable.setNeverSuggest(true, editor) } == .unreadable
        try Data(#"{"names":{},"preferences":{},"version":1}"#.utf8).write(to: long)
        try check(unasked && !PreferenceStore(file: long).readable,
                  "a mark that cannot be asked about is not taken to be absent, with a store or without")
        try manager.removeItem(at: long)

        // Between reading and looking again, the file is replaced.
        try removed.reset(.all, confirmed: true)
        try removed.setNeverSuggest(true, editor)
        let first = try Data(contentsOf: file)
        try removed.setNeverSuggest(true, other)
        let second = try Data(contentsOf: file)
        var once = false
        var always = false
        let reader = PreferenceStore(file: file, at: { moment in
            guard moment == .read, once || always else { return }
            once = false
            try? second.write(to: file, options: .atomic)
        })
        // A new file at the path, so the reader looks again.
        try first.write(to: file, options: .atomic)
        once = true
        try check(reader.scoring().never == [editor, other] && reader.readable,
                  "a file replaced while being read is read again")
        always = true
        try first.write(to: file, options: .atomic)
        let restless = reader.scoring()
        try check(!restless.readable && restless.never == [editor, other],
                  "a file that keeps changing while being read fails closed")
        always = false
        try check(reader.scoring().readable, "and reads again once it holds still")
    }

    static func nameKeyTests() throws {
        func record(_ pid: pid_t, _ path: String, start: UInt64 = 1_000) -> ProcessRecord {
            ProcessRecord(identity: ProcessIdentity(pid: pid, uid: getuid(), startSeconds: start, startMicros: 0),
                          parent: 1, flags: 0, path: path, name: (path as NSString).lastPathComponent, counters: nil)
        }
        let python = "/usr/local/bin/python3"
        func key(_ arguments: [String], folder: String? = "/work/a", path: String? = nil, pid: pid_t = 20,
                 start: UInt64 = 1_000, owner: ProcessIdentity? = nil) -> NameKey? {
            let process = record(pid, path ?? python, start: start)
            var environment = IdentityEngine.Environment()
            environment.arguments = { _, limit in Array(arguments.prefix(limit)) }
            environment.workingDirectory = { _ in folder }
            environment.identity = { _ in owner ?? process.identity }
            return NameKey.command(process, environment: environment)
        }
        let command = [python, "sunucu.py", "--port", "8000"]
        let first = key(command)
        try check(first != nil && first == key(command, pid: 999, start: 5_000),
                  "the same command in the same folder keeps its name across restarts")
        try check(first != key(command, folder: "/work/b")
                    && first != key([python, "sunucu.py", "--port", "8001"])
                    && first != key(command, path: "/opt/venv/bin/python3"),
                  "another folder, argument or interpreter is another thing")
        try check(key([python]) == nil && key([python, "-i"]) == nil && key([python, "-c", "pass"]) == nil,
                  "an interpreter that names nothing it runs gets no name key")
        try check(key(command, folder: nil) == nil && key(command, folder: "") == nil && key([]) == nil
                    && key(command + Array(repeating: "x", count: 252)) == nil
                    && key(command + [String(repeating: "x y", count: 700)]) == nil,
                  "a command line or folder not read whole gives no name key")
        try check(key(command, owner: record(20, python, start: 2).identity) == nil,
                  "a PID that changed hands gives no name key")
        try check(key(command + ["sk-abcdefgh"]) == nil, "a command line holding a key is not kept, even as a digest")
        try check(key([python, "x.py"], path: "/Applications/Server") == nil && key(command, path: "/bin/zsh") == nil,
                  "a bare program path is too weak to carry a name")
        try check(key(["node", "/x/node_modules/@anthropic-ai/claude-code/cli.js"], path: "/usr/local/bin/node") == nil
                    && key(["node", "/opt/bin/codex"], path: "/usr/local/bin/node") == nil,
                  "Claude Code and Codex run by a runtime get no command name key")

        let app = appIdentity("/Applications/Editor.app")
        try check(NameKey.app(app) == NameKey.app(appIdentity("/Applications/Editor.app", pid: 77))
                    && NameKey.app(app) != NameKey.app(appIdentity("/Applications/Editor 2.app"))
                    && NameKey.app(app) != NameKey.app(appIdentity("/Applications/Editor.app", bundleID: "local.other")),
                  "an app is named by bundle ID and place, never by PID")

        func session(_ pid: pid_t, _ identifier: String?, _ confidence: Confidence, recorded: Bool = true) -> SessionEntry {
            SessionEntry(id: record(pid, "/opt/bin/claude").identity, title: "Başlık",
                         origin: SessionClaim(.desktop, .verified, ""),
                         identification: SessionClaim(recorded, confidence, ""), interactive: true,
                         sessionID: identifier.map { Opaque($0) }, hostID: nil,
                         project: SessionClaim(nil, .unknown, ""), members: [],
                         memory: SessionClaim(SessionMemory([]), .unknown, ""),
                         state: SessionClaim(.unknown, .unknown, ""))
        }
        let known = NameKey.session(session(30, "oturum-1", .verified))
        try check(known != nil && known == NameKey.session(session(31, "oturum-1", .verified))
                    && known != NameKey.session(session(30, "oturum-2", .verified)),
                  "a session keeps its name by its identifier, not its PID")
        try check(NameKey.session(session(30, nil, .verified)) == nil
                    && NameKey.session(session(30, "oturum-1", .likely)) == nil
                    && NameKey.session(session(30, "oturum-1", .unknown, recorded: false)) == nil,
                  "a session not surely identified gets no name key")
    }
}
