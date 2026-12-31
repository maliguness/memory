import CoreGraphics
import Foundation
import Observation
import ServiceManagement

struct PanelNotice {
    let text: String
    var failed = false
    /// Only for what did not answer the normal request.
    var forceTarget: QuitTarget? = nil
}

struct PanelApp: Hashable {
    let id: String
    let name: String
}

/// What the panel asks for. The monitor fills these in; a preview leaves them doing nothing.
struct PanelActions {
    var quit: (QuitTarget, _ riskConfirmed: Bool, _ force: Bool) -> Void = { _, _, _ in }
    var clearNotice: () -> Void = {}
    var setNeverSuggest: (Bool, PreferenceSubject) -> Void = { _, _ in }
    /// nil ends the snooze.
    var snooze: (PreferenceSubject, Date?) -> Void = { _, _ in }
    var reset: (PreferenceStore.Reset, _ confirmed: Bool) -> Void = { _, _ in }
    var setName: (String?, NameKey) -> Void = { _, _ in }
    var setInterval: (Int) -> Void = { _ in }
    var protect: (PanelApp) -> Void = { _ in }
    var unprotect: (String) -> Void = { _ in }
    var setLaunchAtLogin: (Bool) -> Void = { _ in }
    var openLoginSettings: () -> Void = {}
    var openFullDiskSettings: () -> Void = {}
    var openActivityMonitor: () -> Void = {}
    /// The number alone, for Activity Monitor's search field. false when the process changed or ended.
    var copyPID: (ProcessIdentity) -> Bool = { _ in false }
    /// false when the PID no longer is the process it was listed for.
    var copy: (ProcessIdentity, ProcessDetailText) -> Bool = { _, _ in false }
    var openFiles: (ProcessIdentity) -> String? = { _ in nil }
    var activeClaudeSessions: () async -> Int = { 0 }
    var isInFront: (QuitTarget) -> Bool = { _ in false }
    /// The target read afresh; the date is when it was asked about.
    var reread: @MainActor (TargetInfo, Date) async -> QuitReading = { asked, _ in QuitReading(info: asked) }
    var quitMemory: () -> Void = {}
}

/// The panel's own state, and what the monitor last handed it.
@MainActor
@Observable
final class PanelState {
    enum Tab: Hashable { case suggestions, applications }

    struct Pending {
        enum Kind {
            case quit(TargetInfo)
            case force(TargetInfo)
            case reset(PreferenceStore.Reset)
        }
        let kind: Kind
        let id = UUID()
        /// What the question has warned about, for a close.
        var risk = QuitRisk()
        /// What had changed when it was last answered.
        var news: [String] = []
        let askedAt = Date()
    }

    static let size = CGSize(width: 400, height: 560)

    var memory: SystemMemory?
    /// °C, nil where it cannot be read.
    var chipTemperature: Double?
    var history = MemoryHistory()
    var data: PanelData?
    var notice: PanelNotice?
    var isQuitting = false
    var interval = 5
    var protectedApps: [String: String] = [:]
    var openApps: [PanelApp] = []
    var loginStatus: SMAppService.Status = .notRegistered
    var loginError: String?
    var fullDiskGranted = false

    var tab = Tab.applications
    var detail: PanelTarget?
    var showsSettings = false
    /// Counts closes of the panel, which lets go of the pointer highlight.
    var hoverEpoch = 0
    var showsBackground = false
    var showsSearch = false
    var search = ""
    var showsSmallSafe = false
    var showsAllReview = false
    var expandedGroups: Set<String> = []
    var collapsed: Set<ProcessIdentity> = []
    var scrollTarget: String?
    var pending: Pending?
    /// The second look before a close is under way.
    var isChecking = false
    /// The height the panel asks for: less than full only when there is nothing to suggest.
    var panelHeight = PanelState.size.height {
        didSet { if panelHeight != oldValue { heightChanged?() } }
    }

    @ObservationIgnored var heightChanged: (() -> Void)?
    @ObservationIgnored var actions = PanelActions()

    /// Claude sessions that sit idle and that Memory does not close itself. Listed under any pressure,
    /// for the user to end in Activity Monitor; nothing here closes them.
    var idleSessions: [PanelProcess] {
        (data?.groups ?? []).flatMap(\.allProcesses)
            .filter { $0.session?.state == .idle && $0.quit == nil }
    }

    /// Under normal pressure nothing is suggested.
    var hasSuggestions: Bool {
        guard let pressure = memory?.pressure, pressure != .normal else { return false }
        return data?.suggestions.isEmpty == false
    }

    /// What the Öneriler tab holds, for the line that leads there; folded candidates count too.
    /// nil when there is nothing to see.
    var suggestionSummary: String? {
        let candidates = hasSuggestions ? data?.suggestions ?? [] : []
        let idle = idleSessions.count
        let parts = [candidates.isEmpty ? nil
                        : "\(candidates.count) \(candidates.allSatisfy(\.isSmall) ? "küçük aday" : "aday")",
                     idle == 0 ? nil : "\(idle) boşta Claude oturumu"].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var sections: SuggestionSections { SuggestionSections(data?.suggestions ?? []) }
    /// The folded review candidates on screen: none until asked for.
    var openedReview: [PanelSuggestion] { showsAllReview ? sections.moreReview : [] }

    /// A detail whose process is gone is left, rather than kept behind the list.
    func update(_ data: PanelData?) {
        self.data = data
        if let data, let detail, data.info(detail) == nil { self.detail = nil }
    }

    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isSearching: Bool { !query.isEmpty }
    var isSearchingByPID: Bool { isSearching && query.allSatisfy(\.isNumber) }

    func searchResults() -> [(process: PanelProcess, group: PanelGroup)] {
        let query = query
        return (data?.groups ?? []).flatMap { group in
            group.allProcesses
                .filter {
                    [group.showsCard ? group.name : "", $0.name, $0.executable, $0.identity.project ?? "",
                     $0.session?.title ?? ""].contains { $0.localizedStandardContains(query) }
                        || String($0.pid).hasPrefix(query)
                }
                .map { (process: $0, group: group) }
        }
    }

    /// Rows of an open card, with collapsed branches left out.
    func tree(of group: PanelGroup) -> [(process: PanelProcess, depth: Int)] {
        func walk(_ process: PanelProcess, _ depth: Int) -> [(process: PanelProcess, depth: Int)] {
            let entry = [(process: process, depth: depth)]
            if collapsed.contains(process.id) { return entry }
            return entry + process.children.flatMap { walk($0, depth + 1) }
        }
        return group.processes.flatMap { walk($0, 0) }
    }

    func toggle(group id: String) { expandedGroups.formSymmetricDifference([id]) }
    func toggle(_ process: ProcessIdentity) { collapsed.formSymmetricDifference([process]) }

    func toggleSearch() {
        showsSearch.toggle()
        if !showsSearch { search = "" }
        detail = nil
        showsSettings = false
        showsBackground = false
    }

    /// A detail returns to the list it was opened from.
    func back() {
        if detail != nil {
            detail = nil
        } else {
            showsSettings = false
            showsBackground = false
        }
    }

    /// Every opening starts on the applications list, not where the panel was left. The notice stays:
    /// it may report a close that finished while the panel was hidden.
    func returnHome() {
        tab = .applications
        detail = nil
        pending = nil
        showsSettings = false
        showsBackground = false
        showsSearch = false
        search = ""
        showsSmallSafe = false
        showsAllReview = false
        expandedGroups = []
        collapsed = []
        scrollTarget = nil
    }

    /// Closes the topmost layer; false when the panel itself should close.
    func handleEscape() -> Bool {
        if pending != nil { pending = nil; return true }
        if detail != nil || showsSettings || showsBackground { back(); return true }
        if showsSearch { toggleSearch(); return true }
        return false
    }

    // MARK: Confirmations

    func requestQuit(_ info: TargetInfo) {
        guard let target = info.quit, !isQuitting else { return }
        actions.clearNotice()
        let info = data?.current(target) ?? info
        pending = Pending(kind: .quit(info), risk: QuitRisk(info, inFront: actions.isInFront(target)))
    }

    /// Claude's sessions at work, counted after the question is on screen.
    func countSessions() async {
        guard let asked = pending, case .quit(let info) = asked.kind, info.quit?.isClaudeApp == true else { return }
        let count = await actions.activeClaudeSessions()
        if pending?.id == asked.id { pending?.risk.activeSessions = max(asked.risk.activeSessions, count) }
    }

    /// Asked from the notice of an unanswered close. The notice stays: it is what allows forcing.
    func requestForce(_ target: QuitTarget) {
        guard !isQuitting else { return }
        guard let info = data?.current(target) else {
            refuse(target, data?.info(.process(target.identity)))
            return
        }
        pending = Pending(kind: .force(info), risk: QuitRisk(info, inFront: actions.isInFront(target)))
    }

    /// What clears "never suggest" asks first.
    func requestReset(_ what: PreferenceStore.Reset) {
        if what == .neverSuggest || what == .all { pending = Pending(kind: .reset(what)) }
        else { actions.reset(what, false) }
    }

    func confirm() async {
        guard let pending, !isChecking else { return }
        switch pending.kind {
        case .quit(let info): await close(info, force: false, asked: pending)
        case .force(let info): await close(info, force: true, asked: pending)
        case .reset(let what):
            self.pending = nil
            actions.reset(what, true)
        }
    }

    /// The only way a close is sent, forced or not. Looks again first: a target that is gone or became
    /// protected is left alone, and whatever the question did not warn about asks anew.
    private func close(_ info: TargetInfo, force: Bool, asked: Pending) async {
        guard let target = info.quit else { pending = nil; return }
        isChecking = true
        defer { isChecking = false }
        let reading = await actions.reread(info, asked.askedAt)
        // Cancelled meanwhile, or the panel was closed.
        guard pending?.id == asked.id else { return }
        guard let now = reading.info, now.quit == target else {
            pending = nil
            refuse(target, reading.info)
            return
        }
        let risk = QuitRisk(now, inFront: reading.inFront, usedSince: reading.usedSince,
                            activeSessions: reading.activeSessions)
        let news = risk.news(since: asked.risk)
        guard news.isEmpty else {
            pending = Pending(kind: force ? .force(now) : .quit(now), risk: asked.risk.merged(with: risk),
                              news: news)
            return
        }
        pending = nil
        // An idle utility is sent unconfirmed, so that the engine checks once more that it still is one.
        actions.quit(target, force || !(asked.risk.isPassive && risk.isPassive), force)
        if detail != nil { back() }
    }

    /// Says why nothing was sent, in place of the earlier notice and its offer to force.
    private func refuse(_ target: QuitTarget, _ now: TargetInfo?) {
        actions.clearNotice()
        let why = now.map { $0.quit == nil ? $0.reason : "Süreç değişti; yeniden deneyin." }
            ?? "Artık çalışmıyor veya değişti."
        notice = PanelNotice(text: "\(target.label) kapatılmadı. \(why)", failed: true)
    }
}
