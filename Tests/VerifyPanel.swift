import Foundation

extension Verify {
    static func panelMappingTests() throws {
        typealias F = PanelFixtures
        let scene = F.scene()
        let data = PanelBuilder.build(scene.input())
        let listed = data.groups.flatMap(\.allProcesses)
        try check(listed.count == scene.sample.allProcesses.count && Set(listed.map(\.id)).count == listed.count,
                  "panel: every sampled process is listed exactly once")

        let claude = data.groups.first { $0.id == PanelBuilder.claudeGroupID }!
        try check(Set(claude.allProcesses.map(\.pid)) == [201, 202, 203, 301, 401],
                  "panel: the Claude Code group holds exactly the sessions' processes")
        let app = data.groups.first { $0.name == "Claude" }!
        try check(app.held.measured == 930 * F.megabyte && claude.held.measured == 1_345 * F.megabyte,
                  "panel: session memory is not counted again in the Claude app")

        let session = claude.processes.first { $0.pid == 201 }!
        try check(session.name == F.secretTitle && session.session?.title == F.secretTitle && !session.isUserNamed,
                  "panel: a session carries Claude's title, not as a user name")
        try check(session.session?.total.measured == 845 * F.megabyte && session.session?.total.count == 3
                    && session.held.measured == 540 * F.megabyte,
                  "panel: a session states its own memory and its total, each process once")
        try check(session.children.map(\.pid) == [202] && session.children[0].children.map(\.pid) == [203],
                  "panel: child processes are nested with their PIDs")
        try check(!session.detail.text().contains(F.secretTitle) && !session.detail.text().contains("Memory"),
                  "panel: copied details carry neither title nor project")
        try check(claude.processes.first { $0.pid == 401 }?.name == "Claude Code süreci (oturum doğrulanamadı)",
                  "panel: an unverified process is not called a session")

        let offered = Set(scene.sample.allProcesses.compactMap(\.target?.identity)
            + scene.sample.rows.compactMap(\.target?.identity))
        try check(listed.compactMap(\.quit?.identity).allSatisfy(offered.contains),
                  "panel: only the sample's own quit targets are offered")
        try check(listed.allSatisfy { ($0.quit == nil) == ($0.suitability == .protected) },
                  "panel: what has no target is shown as protected, and nothing else")

        try check(app.quit == nil && app.allProcesses.first { $0.pid == 100 }?.quit == nil
                    && app.suitability == .protected && app.protectionNote == "Kapatma bu sürümde kapalı"
                    && app.identity.effect == DesktopSessionGuard.applicationQuitClosed
                    && data.info(for: app).quit == nil,
                  "panel: the Claude application offers no close and says why")
        try check(data.groups.first { $0.name == "Safari" }?.quit != nil, "panel: other apps keep their close")
        var offeredClaude = scene
        offeredClaude.ranked = [F.ranked(scene.sample.allProcesses.first { $0.id.pid == 100 }!, .review, "x",
                                         app: scene.sample.rows[0].identity)]
        try check(PanelBuilder.build(offeredClaude.input()).suggestions.isEmpty,
                  "panel: the Claude application is not suggested while it cannot be closed")

        let textEdit = data.groups.first { $0.name == "TextEdit" }!
        try check(textEdit.quit == nil && textEdit.reason.contains("Codex’in başlattığı bir iş")
                    && textEdit.allProcesses.filter(\.causesProtection).map(\.pid) == [901],
                  "panel: protection from Codex work is explained on the parent app")

        let server = data.groups.first { $0.processes.first?.pid == 500 }!
        try check(server.showsCard && !server.quitsAsApp && server.allProcesses.map(\.pid) == [500, 501],
                  "panel: a development program outside apps has its own card")
        try check(data.groups.first { $0.id == PanelBuilder.backgroundGroupID }?.showsCard == false
                    && !data.sortedCards.contains { $0.id == PanelBuilder.backgroundGroupID },
                  "panel: the rest is only on the background list")

        try check(data.suggestions.map(\.suitability) == [.review, .review, .safe, .safe],
                  "panel: suggestions keep the engine's tiers")
        try check(data.suggestions.map(\.isSmall) == [false, false, true, true],
                  "panel: small safe candidates are marked for folding")
        try check(data.info(data.suggestions[0].target)?.held.measured == 2_280 * F.megabyte
                    && data.suggestions[1].held.measured == 690 * F.megabyte,
                  "panel: an app's gain is its whole group, a process's only its own")

        var more = scene
        more.ranked = [F.ranked(more.sample.allProcesses.first { $0.id.pid == 800 }!, .safe, "x"),
                       F.ranked(more.sample.allProcesses.first { $0.id.pid == 500 }!, .excluded, "x")]
        try check(PanelBuilder.build(more.input()).suggestions.isEmpty,
                  "panel: neither excluded targets nor targets without a quit target are suggested")

        let key = NameKey.session(scene.sessions.sessions[0])!
        let named = PanelBuilder.build(scene.input(names: [key: "Benim panelim"]))
        let renamed = named.groups[0].allProcesses.first { $0.pid == 201 }!
        try check(renamed.name == "Benim panelim" && renamed.isUserNamed && renamed.session?.title == F.secretTitle
                    && renamed.suitability == session.suitability,
                  "panel: a user's name replaces the title shown and changes no judgement")

        try check(PanelActivity.combined([nil, nil]) == nil && PanelActivity.combined([.waiting, nil]) == .unclear
                    && PanelActivity.combined([.running, nil]) == .running
                    && PanelActivity.combined([.waiting, .idle]) == .waiting,
                  "panel: an unknown part keeps a group from reading as quiet")
        try check(PanelFormat.memory(SessionMemory([nil])) == "Ölçülemedi"
                    && PanelFormat.memory(SessionMemory([2 * F.megabyte, nil])) == "≥ 2 MB"
                    && PanelFormat.memory(1_536 * F.megabyte) == "1,5 GB",
                  "panel: missing measures are said, not counted as zero")
    }

    /// What Öneriler folds away, and that nothing else folds anything.
    @MainActor
    static func panelFoldTests() throws {
        typealias F = PanelFixtures
        let scene = F.crowded()
        let state = PanelState()
        state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: .warning)
        state.update(PanelBuilder.build(scene.input()))
        let data = state.data!
        func pids(_ list: [PanelSuggestion]) -> [pid_t] {
            list.compactMap { if case .process(let id) = $0.target { id.pid } else { nil } }
        }
        let sections = state.sections
        // Safari is a whole app, so it is a group and not one of the PIDs.
        try check(sections.review.count == 5 && pids(sections.review) == [500, 820, 822, 824],
                  "panel fold: the first five review candidates of 100 MB or more are listed")
        try check(pids(sections.moreReview) == [821, 823, 825, 826, 827, 828, 829, 830],
                  "panel fold: the rest, small ones too, stay in the engine's order behind the control")
        try check(data.suggestions.filter { $0.suitability == .review }.count == 13
                    && sections.review.count + sections.moreReview.count == 13
                    && Set(data.suggestions.map(\.id)).count == data.suggestions.count,
                  "panel fold: every review candidate is in one of the two, once")
        try check(pids(sections.safe).isEmpty && sections.smallSafe.count == 2 && !state.showsAllReview
                    && !state.showsSmallSafe && state.openedReview.isEmpty && state.hasSuggestions,
                  "panel fold: everything starts folded and safe candidates fold as before")
        state.showsAllReview = true
        try check(state.openedReview.map(\.id) == sections.moreReview.map(\.id) && state.openedReview.count == 8,
                  "panel fold: opening shows all the rest")
        state.showsAllReview = false

        var mixed = scene
        mixed.ranked = [821, 827, 823, 825].map { pid in
            F.ranked(mixed.sample.allProcesses.first { $0.id.pid == pid_t(pid) }!, .review, "x")
        }
        let split = SuggestionSections(PanelBuilder.build(mixed.input()).suggestions)
        try check(pids(split.review) == [827, 825] && pids(split.moreReview) == [821, 823],
                  "panel fold: 100 MB and unreadable are listed, 99 MB and less are folded")

        var large = scene
        large.ranked = [F.ranked(large.sample.allProcesses.first { $0.id.pid == 820 }!, .safe, "x")]
        let shown = SuggestionSections(PanelBuilder.build(large.input()).suggestions)
        try check(pids(shown.safe) == [820] && shown.smallSafe.isEmpty && shown.moreReview.isEmpty,
                  "panel fold: a safe candidate of 100 MB or more is listed directly")

        var small = scene
        small.ranked = [821, 828].map { pid in
            F.ranked(small.sample.allProcesses.first { $0.id.pid == pid_t(pid) }!, .review, "x")
        }
        state.update(PanelBuilder.build(small.input()))
        try check(state.sections.review.isEmpty && state.sections.moreReview.count == 2 && state.hasSuggestions,
                  "panel fold: only small review candidates are still reachable")
        state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: .normal)
        try check(!state.hasSuggestions, "panel fold: under normal pressure the panel stays compact")

        var excluded = scene
        excluded.ranked = scene.ranked.map { ($0.target, Assessment(tier: .excluded, reason: "x", safety: 0,
                                                                    gainCeiling: nil)) }
        state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: .warning)
        state.update(PanelBuilder.build(excluded.input()))
        try check(state.sections.moreReview.isEmpty && !state.hasSuggestions,
                  "panel fold: what is excluded is not a hidden candidate")

        // Uygulamalar: cards opened fully and the background screen, whatever anything holds.
        state.update(data)
        let inCards = data.sortedCards.flatMap { state.tree(of: $0) }.map(\.process.id)
        let everything = Set(scene.sample.allProcesses.map(\.id))
        try check(Set(inCards + data.background.map(\.process.id)) == everything,
                  "panel fold: every process is on a card or on the background list")
        try check([800, 821, 827, 828].allSatisfy { pid in
            data.background.contains { $0.process.pid == pid_t(pid) }
        }, "panel fold: small and unreadable processes are on the background list")
        try check(everything.allSatisfy { id in
            state.search = String(id.pid)
            return state.searchResults().contains { $0.process.id == id }
        }, "panel fold: search finds every process by its PID")
    }

    /// A confirmation answered after things changed.
    @MainActor
    static func panelRecheckTests() async throws {
        typealias F = PanelFixtures
        let base = PanelBuilder.build(F.scene().input())
        /// The data with one process edited, wherever it is.
        func edited(_ pid: pid_t, _ edit: (inout PanelProcess) -> Void) -> PanelData {
            func walk(_ process: PanelProcess) -> PanelProcess {
                var process = process
                if process.pid == pid { edit(&process) }
                process.children = process.children.map(walk)
                return process
            }
            var data = base
            for index in data.groups.indices { data.groups[index].processes = data.groups[index].processes.map(walk) }
            return data
        }
        let target = base.info(.process(F.identity(500)))!.quit!

        /// Asks about `shown`, answers it with `reading`, and says what happened.
        func answer(shown: PanelData, _ reading: QuitReading, frontWhenAsked: Bool = false, force: Bool = false)
            async -> (state: PanelState, sent: () -> [(Bool, Bool)]) {
            let state = PanelState()
            final class Sent { var all: [(Bool, Bool)] = [] }
            let sent = Sent()
            state.actions.quit = { _, confirmed, force in sent.all.append((confirmed, force)) }
            state.actions.isInFront = { _ in frontWhenAsked }
            // Use is measured from the latest question, so it is not seen again after asking anew.
            var looks = 0
            state.actions.reread = { _, _ in
                looks += 1
                var now = reading
                if looks > 1 { now.usedSince = false }
                return now
            }
            state.update(shown)
            if force { state.requestForce(target) } else { state.requestQuit(shown.current(target)!) }
            await state.confirm()
            return (state, { sent.all })
        }
        let same = base.current(target)!
        var result = await answer(shown: base, QuitReading(info: same))
        try check(result.sent().map(\.0) == [true] && result.state.pending == nil,
                  "panel recheck: an unchanged target is closed once, as confirmed")

        let running = edited(500) { $0.activity = .running }.current(target)!
        let active = edited(500) { $0.activeReason = "Etkinlik gözlendi." }.current(target)!
        let unclear = edited(500) { $0.activity = .unclear }.current(target)!
        let spawned = edited(500) { process in
            var child = process.children[0]
            child.children = []
            let added = PanelProcess(
                id: F.identity(502), name: "yeni", executable: child.executable, path: child.path, bytes: 1,
                parentPID: 500, parentName: "node", identity: child.identity, suitability: .review,
                reason: "", quit: nil, detail: child.detail)
            process.children.append(added)
        }.current(target)!
        for (reading, what) in [(QuitReading(info: running), "work started"),
                                (QuitReading(info: active), "activity was seen"),
                                (QuitReading(info: unclear), "the state became unknown"),
                                (QuitReading(info: spawned), "it started a process"),
                                (QuitReading(info: same, inFront: true), "it came to the front"),
                                (QuitReading(info: same, usedSince: true), "it was used meanwhile")] {
            result = await answer(shown: base, reading)
            try check(result.sent().isEmpty && result.state.pending?.news.isEmpty == false,
                      "panel recheck: nothing is sent and it asks anew when \(what)")
            await result.state.confirm()
            try check(result.sent().map(\.0) == [true] && result.state.pending == nil,
                      "panel recheck: the new answer closes it when \(what)")
        }

        result = await answer(shown: base, QuitReading(info: same, inFront: true), frontWhenAsked: true)
        try check(result.sent().count == 1, "panel recheck: what was already warned about is not asked again")

        let locked = edited(500) {
            $0.quit = nil
            $0.suitability = .protected
            $0.reason = "Aktif Codex geliştirme zinciri korunuyor."
        }.info(.process(F.identity(500)))!
        for reading in [QuitReading(info: locked), QuitReading(info: nil)] {
            result = await answer(shown: base, reading)
            try check(result.sent().isEmpty && result.state.pending == nil && result.state.notice?.failed == true,
                      "panel recheck: what became protected or is gone is not closed, and it is said")
        }

        // A forced close goes through the same second look.
        func isForce(_ pending: PanelState.Pending?) -> Bool { if case .force = pending?.kind { true } else { false } }
        result = await answer(shown: base, QuitReading(info: same), force: true)
        try check(result.sent().map(\.0) == [true] && result.sent().map(\.1) == [true] && result.state.pending == nil,
                  "panel force: an unchanged target is forced once")
        for (reading, what) in [(QuitReading(info: running), "work started"),
                                (QuitReading(info: active), "activity was seen"),
                                (QuitReading(info: spawned), "it started a process"),
                                (QuitReading(info: same, inFront: true), "it came to the front"),
                                (QuitReading(info: same, usedSince: true), "it was used meanwhile")] {
            result = await answer(shown: base, reading, force: true)
            try check(result.sent().isEmpty && isForce(result.state.pending)
                        && result.state.pending?.news.isEmpty == false,
                      "panel force: nothing is sent and it asks anew, still to force, when \(what)")
            await result.state.confirm()
            try check(result.sent().map(\.1) == [true] && result.state.pending == nil,
                      "panel force: the new answer forces it when \(what)")
        }
        for reading in [QuitReading(info: locked), QuitReading(info: nil)] {
            result = await answer(shown: base, reading, force: true)
            try check(result.sent().isEmpty && result.state.pending == nil && result.state.notice?.failed == true
                        && result.state.notice?.forceTarget == nil,
                      "panel force: what became protected or is gone is left alone, and the offer goes")
        }
        let late = PanelState()
        var cleared = 0, forced = 0
        late.actions.quit = { _, _, _ in forced += 1 }
        late.actions.clearNotice = { cleared += 1 }
        late.update(edited(500) { $0.quit = nil; $0.suitability = .protected })
        late.requestForce(target)
        await late.confirm()
        try check(late.pending == nil && cleared == 1 && forced == 0 && late.notice?.failed == true,
                  "panel force: a target protected before the question is not asked about")
        late.update(base)
        late.requestForce(target)
        late.actions.reread = { asked, _ in
            late.pending = nil
            return QuitReading(info: asked)
        }
        await late.confirm()
        try check(forced == 0 && cleared == 1 && !late.isChecking,
                  "panel force: cancelling during the second look sends nothing and keeps the offer")

        let passive = edited(500) { $0.isPassive = true }
        result = await answer(shown: passive, QuitReading(info: passive.current(target)!))
        try check(result.sent().map(\.0) == [false],
                  "panel recheck: an idle utility goes unconfirmed, so the engine checks it once more")
        result = await answer(shown: passive, QuitReading(info: same))
        try check(result.sent().isEmpty && result.state.pending?.news == ["Artık boşta görünmüyor."],
                  "panel recheck: an idle utility that stopped being one is asked about again")

        // Cancelled while it was being read.
        let state = PanelState()
        var sends = 0
        state.actions.quit = { _, _, _ in sends += 1 }
        state.actions.reread = { asked, _ in
            state.pending = nil
            return QuitReading(info: asked)
        }
        state.update(base)
        state.requestQuit(same)
        await state.confirm()
        try check(sends == 0 && !state.isChecking, "panel recheck: cancelling during the second look sends nothing")

        // The build keeps the Claude application's close shut; its question is still tried as if open.
        var open = base
        let index = open.groups.firstIndex { $0.name == "Claude" }!
        open.groups[index].quit = F.scene().sample.rows[0].target
        let claude = open.groups[index]
        let asked = PanelState()
        var seen = 0
        asked.actions.quit = { _, _, _ in sends += 1 }
        asked.actions.activeClaudeSessions = { seen }
        asked.actions.reread = { asked, _ in QuitReading(info: asked, activeSessions: 2) }
        asked.update(open)
        asked.requestQuit(open.info(for: claude))
        seen = 1
        await asked.countSessions()
        try check(asked.pending?.risk.activeSessions == 1, "panel recheck: the question records the sessions it showed")
        await asked.confirm()
        try check(sends == 0 && asked.pending?.risk.activeSessions == 2,
                  "panel recheck: more sessions at work ask anew")
    }

    static func panelWatchTests() throws {
        func key(_ pid: pid_t) -> ForegroundKey { ForegroundKey(pid: pid, launchDate: Date(timeIntervalSince1970: 1)) }
        let start = Date(timeIntervalSince1970: 50_000)
        let wall = ContinuousClock.now
        let awake = SuspendingClock.now
        var watch = ForegroundWatch(since: start)
        /// Seconds since the start on the wall, and how many of them the Mac was awake.
        func tick(_ front: ForegroundKey?, _ seconds: Int, awake up: Int? = nil, every: Int = 10) -> WatchGap? {
            watch.tick(front: front, at: start.addingTimeInterval(Double(seconds)), next: .seconds(every),
                       wall: wall.advanced(by: .seconds(seconds)), awake: awake.advanced(by: .seconds(up ?? seconds)))
        }
        func unused(_ pid: pid_t, at seconds: Int) -> Double {
            watch.history.unused(of: key(pid), at: start.addingTimeInterval(Double(seconds)))
        }
        try check(tick(key(1), 0) == nil && tick(key(1), 10) == nil && tick(key(2), 20) == nil
                    && watch.history.current == key(2) && unused(2, at: 30) == 0 && unused(1, at: 50) == 30,
                  "panel watch: a switch seen only by looking goes into the history that is scored")
        try check(tick(nil, 30) == nil && watch.history.current == key(2),
                  "panel watch: not knowing what is in front changes nothing")
        try check(tick(key(2), 3_640, awake: 40) == .slept(3_600) && unused(1, at: 3_700) == 60,
                  "panel watch: sleep told only by the clocks restarts the unused time")
        try check(tick(key(2), 3_730, awake: 130) == .stalled(90) && unused(1, at: 3_730) == 0,
                  "panel watch: a stall while awake restarts it too")

        // Ticks ten seconds apart, then one comes late. Meanwhile 2 was used and left, and nothing told of it.
        watch = ForegroundWatch(since: start)
        try check(tick(key(1), 0) == nil && tick(key(1), 11) == nil && unused(2, at: 11) == 11,
                  "panel watch: a tick within the timer's slack is not a break")
        try check(tick(key(1), 36) == .stalled(25) && unused(2, at: 36) == 0,
                  "panel watch: a switch lost in a short gap leaves nothing looking long unused")

        // The limit follows the cadence in force: open panel, then closed again.
        watch = ForegroundWatch(since: start)
        try check(tick(key(1), 0) == nil && tick(key(1), 8, every: 2) == nil && tick(key(1), 10, every: 2) == nil,
                  "panel watch: opening the panel is not a break")
        try check(tick(key(1), 11) == nil && tick(key(1), 21, every: 2) == nil,
                  "panel watch: closing it is not one either")
        try check(tick(key(1), 27, every: 2) == .stalled(6), "panel watch: six seconds is late for a two second tick")
    }

    static func panelSessionFigureTests() throws {
        let data = PanelBuilder.build(PanelFixtures.scene().input())
        func info(_ pid: pid_t) -> TargetInfo { data.info(.process(PanelFixtures.identity(pid)))! }
        try check(info(201).isMainProcessOnly && !info(301).isMainProcessOnly && !info(500).isMainProcessOnly,
                  "panel: a session with processes of its own marks its process figure as such")
        try check(info(201).identity.effect == DesktopSessionGuard.reason && info(201).activity == .running,
                  "panel: a working Desktop session is locked for that reason, saying nothing about its work")
    }

    static func panelHistoryTests() throws {
        var history = MemoryHistory()
        let start = Date(timeIntervalSince1970: 10_000)
        for second in stride(from: 0.0, through: 120, by: 5) {
            history.record(1, at: start.addingTimeInterval(second))
        }
        try check(history.points.count == 3, "panel: history keeps about one point a minute")
        history.record(2, at: start.addingTimeInterval(600))
        try check(history.segments.map(\.count) == [3, 1], "panel: a gap such as sleep breaks the line")
        history.record(nil, at: start.addingTimeInterval(2_300))
        try check(history.points.map(\.used) == [2], "panel: points older than half an hour are dropped")
    }

    @MainActor
    static func panelStateTests() async throws {
        let data = PanelBuilder.build(PanelFixtures.scene().input())
        let state = PanelState()
        var quits: [(QuitTarget, Bool, Bool)] = []
        var resets: [(PreferenceStore.Reset, Bool)] = []
        state.actions.quit = { quits.append(($0, $1, $2)) }
        state.actions.reset = { resets.append(($0, $1)) }
        state.update(data)

        state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: .normal)
        try check(!state.hasSuggestions, "panel state: nothing is suggested under normal pressure")
        state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: .warning)
        try check(state.hasSuggestions, "panel state: suggestions show under raised pressure")

        let safe = data.info(data.suggestions[2].target)!
        state.requestQuit(safe)
        try check(quits.isEmpty && state.pending != nil, "panel state: a close button only asks")
        await state.confirm()
        try check(quits.count == 1 && quits[0].0 == safe.quit && quits[0].1 && !quits[0].2,
                  "panel state: a confirmed close is a normal request, never forced")
        let locked = data.info(.process(PanelFixtures.identity(101)))!
        state.requestQuit(locked)
        try check(state.pending == nil, "panel state: a protected process cannot be asked for")
        state.isQuitting = true
        state.requestQuit(safe)
        state.requestForce(safe.quit!)
        try check(state.pending == nil, "panel state: no second request while one is running")
        state.isQuitting = false
        state.requestForce(safe.quit!)
        try check(state.pending != nil && quits.count == 1, "panel state: forcing asks again")
        state.pending = nil

        state.requestReset(.names)
        state.requestReset(.snoozes)
        try check(resets.map(\.0) == [.names, .snoozes] && resets.allSatisfy { !$0.1 },
                  "panel state: resetting names or snoozes clears no protection")
        for what in [PreferenceStore.Reset.neverSuggest, .all] {
            state.requestReset(what)
            try check(state.pending != nil && resets.count == (what == .all ? 3 : 2),
                      "panel state: clearing protection preferences waits for confirmation (\(what))")
            await state.confirm()
            try check(resets.last?.0 == what && resets.last?.1 == true,
                      "panel state: the confirmed reset says it was confirmed (\(what))")
        }

        state.search = "entegrasyon"
        try check(state.searchResults().map(\.process.pid) == [201], "panel state: a session is found by its title")
        state.search = "50"
        try check(state.searchResults().map(\.process.pid) == [500, 501], "panel state: search finds a PID prefix")

        state.showsSearch = true
        state.detail = safe.target
        state.requestQuit(safe)
        try check(state.handleEscape() && state.pending == nil && state.detail != nil
                    && state.handleEscape() && state.detail == nil
                    && state.handleEscape() && !state.showsSearch && state.search.isEmpty
                    && !state.handleEscape(),
                  "panel state: Escape closes one layer at a time")
        state.detail = .process(PanelFixtures.identity(9_999))
        state.update(data)
        try check(state.detail == nil, "panel state: a detail whose process is gone is left")

        try check(PanelState().tab == .applications, "panel state: the first opening shows the applications")
        state.tab = .suggestions
        state.detail = safe.target
        state.requestQuit(safe)
        state.showsSettings = true
        state.showsBackground = true
        state.showsSearch = true
        state.search = "50"
        state.showsSmallSafe = true
        state.showsAllReview = true
        state.expandedGroups = ["x"]
        state.collapsed = [PanelFixtures.identity(101)]
        state.scrollTarget = "x"
        state.notice = PanelNotice(text: "x")
        state.returnHome()
        try check(state.tab == .applications && state.detail == nil && state.pending == nil
                    && !state.showsSettings && !state.showsBackground && !state.showsSearch && state.search.isEmpty
                    && !state.showsSmallSafe && !state.showsAllReview && state.expandedGroups.isEmpty
                    && state.collapsed.isEmpty && state.scrollTarget == nil && state.notice != nil,
                  "panel state: reopening starts on the applications list and keeps the notice")
    }

    /// The line on Uygulamalar that says what Öneriler holds.
    @MainActor
    static func panelSummaryTests() throws {
        typealias F = PanelFixtures
        let state = PanelState()
        func summary(_ scene: F.Scene, _ pressure: Pressure) -> String? {
            state.memory = SystemMemory(total: 1, used: 1, compressed: 0, swap: 0, pressure: pressure)
            state.update(PanelBuilder.build(scene.input()))
            return state.suggestionSummary
        }
        let scene = F.scene()
        // 401 runs in Claude Desktop, so nothing can close it; 301 is a Terminal session that can be closed.
        func idle(_ pid: pid_t, _ origin: SessionOrigin) -> F.Scene {
            var changed = scene
            let row = scene.sample.allProcesses.first { $0.id.pid == pid }!
            changed.sessions = SessionSnapshot(
                sessions: scene.sessions.sessions.filter { $0.id != row.id }
                    + [F.session([row], title: nil, project: nil, state: .idle, origin: origin)],
                shared: [], detached: [])
            return changed
        }
        let withIdle = idle(401, .desktop)
        try check(state.suggestionSummary == nil && summary(scene, .normal) == nil,
                  "panel summary: without data or with nothing to show there is no line")
        try check(summary(withIdle, .normal) == "1 boşta Claude oturumu",
                  "panel summary: an idle session is counted under any pressure, candidates are not")
        try check(summary(idle(301, .terminal), .normal) == nil,
                  "panel summary: an idle session that has a close of its own is not listed as idle")
        try check(summary(scene, .warning) == "4 aday" && summary(withIdle, .warning) == "4 aday · 1 boşta Claude oturumu",
                  "panel summary: under raised pressure candidates come first, then idle sessions")

        try check(summary(F.crowded(), .critical) == "15 aday", "panel summary: folded candidates are counted")
        let sections = state.sections
        try check([sections.review, sections.moreReview, sections.safe, sections.smallSafe].map(\.count).reduce(0, +) == 15,
                  "panel summary: the number is what the Öneriler tab holds, listed and folded")

        var small = F.crowded()
        small.ranked = [821, 828].map { pid in
            F.ranked(small.sample.allProcesses.first { $0.id.pid == pid_t(pid) }!, .review, "x")
        }
        try check(summary(small, .warning) == "2 küçük aday", "panel summary: only small candidates are called small")
        var excluded = scene
        excluded.ranked = scene.ranked.map { ($0.target, Assessment(tier: .excluded, reason: "x", safety: 0,
                                                                    gainCeiling: nil)) }
        try check(summary(excluded, .warning) == nil, "panel summary: what is excluded makes no line")
    }

    static func panelGrowthTests() throws {
        typealias F = PanelFixtures
        let now = SuspendingClock.now
        /// A process whose memory went evenly between two levels, in megabytes, over the minutes up to now.
        func observed(_ minutes: Int, from first: UInt64, to last: UInt64) -> ProcessActivity {
            func ago(_ minutes: Int) -> SuspendingClock.Instant { now.advanced(by: .seconds(-60 * minutes)) }
            var activity = ProcessActivity(firstSeen: ago(minutes + 10))
            for minute in stride(from: 0, through: minutes, by: 5) {
                let level = first + (last - first) * UInt64(minute) / UInt64(minutes)
                activity.add(ProcessCounters(footprint: level * F.megabyte, cpu: 0, diskRead: 0, diskWrite: 0),
                             at: ago(minutes - minute))
            }
            return activity
        }
        func build(_ scene: F.Scene, _ activity: [pid_t: ProcessActivity]) -> PanelData {
            var input = scene.input { activity[$0.pid] }
            input.now = now
            return PanelBuilder.build(input)
        }
        func info(_ data: PanelData, _ pid: pid_t) -> TargetInfo { data.info(.process(F.identity(pid)))! }
        func card(_ data: PanelData, _ pid: pid_t) -> PanelGroup { data.group(of: .process(F.identity(pid)))! }

        // 500 holds 690 MB. Its card has two processes.
        let scene = F.scene()
        let hour = build(scene, [500: observed(60, from: 90, to: 690)])
        try check(info(hour, 500).technical?.growth == PanelGrowth(rise: 600 * F.megabyte, seconds: 3_600)
                    && info(hour, 500).growthNote == "Son 1 saatte +600 MB, hâlâ büyüyor",
                  "panel growth: a process that kept growing says by how much and since when")
        try check(info(build(scene, [500: observed(35, from: 400, to: 690)]), 500).growthNote
                    == "Son 35 dakikada +290 MB, hâlâ büyüyor",
                  "panel growth: what was watched for less than an hour says so")
        func text(_ minutes: Double) -> String { PanelGrowth(rise: 1_229 * F.megabyte, seconds: minutes * 60).text }
        try check(text(34.9) == "Son 30 dakikada +1,2 GB, hâlâ büyüyor" && text(54.9).hasPrefix("Son 50 dakikada ")
                    && text(55) == "Son 1 saatte +1,2 GB, hâlâ büyüyor" && text(65) == text(55),
                  "panel growth: time is rounded down to five minutes and never reads as more than an hour")
        try check(card(hour, 500).growthNote == "1 süreç büyüyor · +600 MB"
                    && hour.info(for: card(hour, 500)).growthNote == card(hour, 500).growthNote
                    && info(hour, 501).growthNote == nil
                    && hour.groups.filter { $0.growthNote != nil }.map(\.id) == [card(hour, 500).id],
                  "panel growth: its card says that one process grows, and no other card does")

        // The same card with two more, and a program on its own.
        var family = scene
        family.sample = F.sample(scene.sample.rows, background: scene.sample.background + [
            F.row(F.record(502, 500, "/opt/homebrew/bin/node", 1_330), quits: true),
            F.row(F.record(503, 500, "/opt/homebrew/bin/node", 400), quits: true),
            F.row(F.record(510, 1, "/opt/homebrew/bin/node", 1_330), quits: true)])
        family.infos[510] = F.info(.node, .script, "Node.js betiği")
        let several = build(family, [500: observed(60, from: 90, to: 690), 502: observed(60, from: 100, to: 1_330),
                                     503: observed(60, from: 100, to: 400), 510: observed(60, from: 100, to: 1_330)])
        try check(card(several, 500).growthNote == "3 süreç büyüyor · en çok +1,2 GB"
                    && several.info(for: card(several, 500)).growthNote == card(several, 500).growthNote,
                  "panel growth: a card with several growing says how many and the most")
        try check(card(several, 510).growthNote == "Son 1 saatte +1,2 GB, hâlâ büyüyor"
                    && several.info(for: card(several, 510)).growthNote == card(several, 510).growthNote,
                  "panel growth: a card that is one process says what the process says")

        // A session, an app's main process and a candidate: the same Mac, once growing and once level.
        let levels: [pid_t: UInt64] = [201: 540, 500: 690, 700: 1_450, 701: 830]
        let growing = build(scene, levels.mapValues { observed(60, from: 100, to: $0) })
        let level = build(scene, levels.mapValues { observed(60, from: $0, to: $0) })
        try check(levels.keys.allSatisfy { info(growing, $0).growthNote != nil && info(level, $0).growthNote == nil }
                    && card(growing, 201).growthNote == "1 süreç büyüyor · +440 MB",
                  "panel growth: sessions and apps carry it too, and level memory is not growth")
        let judged = zip(growing.groups.flatMap(\.allProcesses), level.groups.flatMap(\.allProcesses))
        try check(judged.allSatisfy { a, b in
            a.id == b.id && a.suitability == b.suitability && a.reason == b.reason && a.quit == b.quit
                && a.isPassive == b.isPassive && a.activity == b.activity
                && QuitRisk(info(growing, a.pid), inFront: false) == QuitRisk(info(level, b.pid), inFront: false)
        } && zip(growing.groups, level.groups).allSatisfy { a, b in
            a.id == b.id && a.suitability == b.suitability && a.reason == b.reason && a.quit == b.quit
                && QuitRisk(growing.info(for: a), inFront: false) == QuitRisk(level.info(for: b), inFront: false)
        }, "panel growth: it changes no judgement, no target and no warning")
        try check(!growing.suggestions.isEmpty
                    && growing.suggestions.map(\.target) == level.suggestions.map(\.target)
                    && growing.suggestions.map(\.suitability) == level.suggestions.map(\.suitability)
                    && growing.suggestions.map(\.reason) == level.suggestions.map(\.reason)
                    && growing.suggestions.map(\.isSmall) == level.suggestions.map(\.isSmall)
                    && growing.sortedCards.map(\.id) == level.sortedCards.map(\.id),
                  "panel growth: it changes neither the suggestions nor any order")
    }

    @MainActor
    static func panelLeftoverTests() async throws {
        typealias F = PanelFixtures
        let scene = F.leftovers()
        let data = PanelBuilder.build(scene.input())
        func card(_ data: PanelData) -> PanelGroup? { data.groups.first { $0.id == PanelBuilder.leftoverGroupID } }
        func process(_ data: PanelData, _ pid: pid_t) -> PanelProcess {
            data.info(.process(F.identity(pid)))!.technical!
        }
        func line(_ process: PanelProcess) -> String? { process.identity.line(isUserNamed: process.isUserNamed) }
        /// The scene with some of its leftovers only.
        func keeping(_ pids: Set<pid_t>) -> F.Scene {
            var scene = scene
            scene.sessions = SessionSnapshot(sessions: scene.sessions.sessions, shared: [],
                                             detached: scene.sessions.detached.filter { pids.contains($0.record.identity.pid) })
            return scene
        }

        guard let group = card(data) else { throw VerificationFailure(description: "panel leftover: no card") }
        try check(group.processes.map(\.pid) == [850, 853, 854, 852] && group.processes[0].children.map(\.pid) == [851]
                    && group.allProcesses.count == 5,
                  "panel leftover: the card nests its processes, first those whose starter is gone, larger ones first")
        try check(data.group(of: .process(F.identity(702)))?.name == "Safari"
                    && process(data, 702).identity.leftover == nil,
                  "panel leftover: what an open app holds stays on the app's card")
        let listed = data.groups.flatMap(\.allProcesses)
        try check(listed.count == scene.sample.allProcesses.count && Set(listed.map(\.id)).count == listed.count,
                  "panel leftover: every process is still listed exactly once")
        try check(card(PanelBuilder.build(F.scene().input())) == nil && card(PanelBuilder.build(keeping([702]).input())) == nil,
                  "panel leftover: without any there is no card")

        // Which session, and what it is called.
        let key = NameKey.session(scene.sessions.sessions[0])!
        let userName = "Benim panelim"
        let renamed = PanelBuilder.build(scene.input(names: [key: userName]))
        var closed = scene
        closed.sessions = SessionSnapshot(sessions: Array(scene.sessions.sessions.dropFirst()), shared: [],
                                          detached: scene.sessions.detached)
        try check([850, 851, 853, 854].allSatisfy { process(data, $0).identity.leftover == .orphaned }
                    && process(data, 852).identity.leftover == .detached(session: F.secretTitle)
                    && process(renamed, 852).identity.leftover == .detached(session: userName)
                    && process(PanelBuilder.build(closed.input()), 852).identity.leftover == .detached(session: nil),
                  "panel leftover: an open session is named as the panel names it, and only where it is listed")

        // What is said.
        let orphaned = PanelLeftover.orphaned, named = PanelLeftover.detached(session: F.secretTitle)
        let unnamed = PanelLeftover.detached(session: nil)
        try check(orphaned.label == "Başlatanı kapandı" && unnamed.label == "Oturumu açık, bağı koptu"
                    && named.label == "Oturumu açık, bağı koptu · " + F.secretTitle,
                  "panel leftover: a row says whether the session is still open")
        try check(orphaned.detail == "Bunu başlatan Claude Code süreci artık çalışmıyor. Hangi oturum olduğu bilinmiyor."
                    && named.detail == "“\(F.secretTitle)” oturumu hâlâ açık, ama bu süreç artık onun altında değil. "
                        + "Kapatırsanız o oturumun işi etkilenebilir."
                    && named.dependency == "“\(F.secretTitle)” oturumu hâlâ açık; bu süreç onun işi olabilir."
                    && unnamed.detail.hasPrefix("Başlatan oturum hâlâ açık, ama")
                    && unnamed.dependency == "Başlatan oturum hâlâ açık; bu süreç onun işi olabilir.",
                  "panel leftover: the detail and the close say what is known of the session")
        try check([named, unnamed].allSatisfy {
            $0.label != orphaned.label && $0.detail != orphaned.detail && $0.dependency != orphaned.dependency
        }, "panel leftover: the two cases never read the same")
        try check(data.info(for: group).effectNote == PanelLeftover.reason
                    && data.info(.process(F.identity(850)))?.effectNote == orphaned.dependency
                    && data.info(.process(F.identity(853)))?.effectNote == nil
                    && data.groups.filter { $0.id != group.id && $0.quit == nil && $0.single == nil }
                        .allSatisfy { data.info(for: $0).effectNote == nil },
                  "panel leftover: the card's detail says that it is not known whether they are needed")
        for shown in [data, renamed] {
            let info = shown.info(for: card(shown)!)
            let said = [orphaned.label, orphaned.detail, orphaned.dependency, line(process(shown, 850)),
                        process(shown, 850).dependency, info.title, info.reason, info.identity.purpose,
                        info.identity.effect, info.identity.context, PanelLeftover.note(isLocked: true),
                        PanelLeftover.note(isLocked: false)].compactMap { $0 }
            try check(said.count == 11 && said.allSatisfy { !$0.contains(F.secretTitle) && !$0.contains(userName) },
                      "panel leftover: neither the card nor what a closed session left names a session")
        }
        try check(listed.allSatisfy { !$0.detail.text().contains(F.secretTitle) },
                  "panel leftover: copied details carry no title")

        // Beside the label the line keeps what it had.
        var ports = scene
        ports.infos[850] = F.info(.node, .devServer, "Yerel sunucu", ports: [3000])
        ports.infos[852] = F.info(.node, .devServer, "Yerel sunucu", ports: [3001])
        let told = PanelBuilder.build(ports.input())
        try check(line(process(told, 850)) == "port 3000 · Başlatanı kapandı"
                    && line(process(told, 852)) == "port 3001 · Oturumu açık, bağı koptu · " + F.secretTitle,
                  "panel leftover: two of the same name are still told apart by their port")
        ports.infos[850] = F.info(.node, .devServer, "Yerel sunucu", project: "Vitrin", launcher: "Claude Code")
        try check(line(process(PanelBuilder.build(ports.input()), 850)) == "Vitrin projesi · Başlatanı kapandı",
                  "panel leftover: the label takes the place of what started it and leaves the project")
        var input = scene.input(names: [key: userName])
        input.commandKey = { $0.identity.pid == 850 ? key : nil }
        let own = process(PanelBuilder.build(input), 850)
        try check(own.name == userName && line(own) == "Sizin verdiğiniz ad · Başlatanı kapandı",
                  "panel leftover: a name of the user's own does not hide what it is")
        let before = PanelBuilder.build(F.scene().input())
        try check(before.groups.flatMap(\.allProcesses).allSatisfy {
            $0.identity.line(isUserNamed: false) == $0.identity.context
                && $0.identity.line(isUserNamed: true) == userNameMarker
        } && line(process(before, 500)) == "Vitrin projesi · Terminal başlattı",
                  "panel leftover: every other process keeps the line it had")

        // What may be closed, and how it is judged.
        let engine = Dictionary(uniqueKeysWithValues: scene.sample.allProcesses.map { ($0.id, $0) })
        let offered = Set(scene.sample.allProcesses.compactMap(\.target?.identity)
            + scene.sample.rows.compactMap(\.target?.identity))
        try check(listed.compactMap(\.quit?.identity).allSatisfy(offered.contains)
                    && group.allProcesses.allSatisfy { $0.quit == engine[$0.id]?.target },
                  "panel leftover: only the sample's own quit targets are offered")
        try check([853, 854].allSatisfy { (pid: pid_t) in
            let shown = process(data, pid)
            return shown.quit == nil && shown.suitability == .protected
                && shown.reason == engine[shown.id]?.recommendation.reason
        }, "panel leftover: what is protected stays so, for its own reason")
        let sections = SuggestionSections(data.suggestions)
        let suggestion = data.suggestions.first { $0.target == .process(F.identity(850)) }
        try check(process(data, 850).suitability == .review && suggestion?.suitability == .review
                    && process(data, 850).reason == "Arka planda ve sakin."
                    && !(sections.safe + sections.smallSafe).contains { $0.id == suggestion?.id },
                  "panel leftover: what the engine calls safe is only worth a look here")
        try check(process(data, 852).suitability == .review && process(data, 852).quit != nil
                    && !data.suggestions.contains { $0.target == .process(F.identity(852)) },
                  "panel leftover: what may be an open session's work can be closed but is not suggested")

        // The card itself closes nothing.
        try check(group.quit == nil && !group.quitsAsApp && group.single == nil && group.showsCard
                    && group.suitability == .review && data.info(for: group).quit == nil,
                  "panel leftover: the card has no close of its own")
        let alone = card(PanelBuilder.build(keeping([850]).input()))!
        try check(alone.allProcesses.map(\.pid) == [850] && alone.single == nil && alone.name == PanelLeftover.groupName
                    && PanelBuilder.build(keeping([850]).input()).info(for: alone).quit == nil,
                  "panel leftover: nor with a single process on it")
        try check(card(PanelBuilder.build(keeping([853, 854]).input()))?.suitability == .protected
                    && PanelLeftover.note(isLocked: true) == "Bu süreçler korunuyor; Memory’den kapatılamaz.",
                  "panel leftover: a card with nothing to close says that it is protected")

        let state = PanelState()
        var sent: [(target: QuitTarget, confirmed: Bool, force: Bool)] = []
        state.actions.quit = { sent.append(($0, $1, $2)) }
        state.update(data)
        state.requestQuit(data.info(.process(F.identity(850)))!)
        var asked: TargetInfo?
        if case .quit(let info)? = state.pending?.kind { asked = info }
        try check(sent.isEmpty && asked?.target == .process(F.identity(850)) && asked?.dependency == orphaned.dependency,
                  "panel leftover: its close button only asks, and says what is not known")
        await state.confirm()
        try check(sent.count == 1 && sent[0].target == engine[F.identity(850)]?.target && sent[0].confirmed
                    && !sent[0].force && state.pending == nil,
                  "panel leftover: the confirmed close is one normal request for that process alone")
    }

    static func panelVersionTests() throws {
        let full: [String: Any] = ["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "5"]
        let unbuilt: [String: Any] = ["CFBundleShortVersionString": "1.2.0"]
        try check(PanelFormat.version(full) == "Sürüm 1.2.0 (5)" && PanelFormat.version(unbuilt) == "Sürüm 1.2.0",
                  "panel version: the settings say which version runs, and the build where it is known")
        try check(PanelFormat.version(full, spoken: true) == "Memory sürümü 1.2.0, yapı 5"
                    && PanelFormat.version(unbuilt, spoken: true) == "Memory sürümü 1.2.0",
                  "panel version: it is read out in words")
        try check(PanelFormat.version(nil) == nil && PanelFormat.version(["CFBundleVersion": "5"]) == nil,
                  "panel version: without a version there is no line")
    }
}
