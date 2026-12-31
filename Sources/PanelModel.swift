import Darwin
import Foundation

// What the Concept 3.2 panel shows. Plain values built from the engines' answers: nothing here
// measures, decides or signals. Session titles live only in these values and are never written.

enum PanelFormat {
    static let locale = Locale(identifier: "tr_TR")

    static func memory(_ bytes: UInt64) -> String {
        let megabytes = bytes / 1_048_576 + (bytes % 1_048_576 >= 524_288 ? 1 : 0)
        return megabytes < 1_024 ? "\(megabytes) MB" : gigabytes(Double(megabytes) / 1_024)
    }

    /// What was measured; "≥" says that something could not be.
    static func memory(_ held: SessionMemory) -> String {
        if held.count > 0, held.unmeasured == held.count { return "Ölçülemedi" }
        return (held.unmeasured > 0 ? "≥ " : "") + memory(held.measured)
    }

    static func gigabytes(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(locale)) + " GB"
    }

    static func gigabytes(bytes: UInt64) -> String { gigabytes(Double(bytes) / 1_073_741_824) }

    static func cpu(_ value: Double) -> String {
        "%" + value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }

    /// The version in an app's own Info.plist, as shown or as read out. nil when it does not say.
    static func version(_ info: [String: Any]?, spoken: Bool = false) -> String? {
        guard let version = info?["CFBundleShortVersionString"] as? String else { return nil }
        let build = info?["CFBundleVersion"] as? String
        return spoken ? "Memory sürümü \(version)" + (build.map { ", yapı \($0)" } ?? "")
            : "Sürüm \(version)" + (build.map { " (\($0))" } ?? "")
    }
}

extension Confidence {
    var title: String { label }

    var symbol: String {
        switch self {
        case .verified: "checkmark.seal"
        case .likely: "seal"
        case .unknown: "questionmark.square.dashed"
        }
    }
}

/// How safe closing looks; how much it holds is a separate matter.
enum Suitability: Hashable {
    case safe, review, keep, protected

    var title: String {
        switch self {
        case .safe: "Güvenli aday"
        case .review: "İnceleme"
        case .keep: "Açık kalmalı"
        case .protected: "Korunuyor"
        }
    }

    var hint: String {
        switch self {
        case .safe: "rahatça kapatabilirsiniz"
        case .review: "kapatmadan önce bakın"
        case .keep: "şu an kullanılıyor"
        case .protected: "kapatılamaz"
        }
    }

    var symbol: String {
        switch self {
        case .safe: "checkmark.circle"
        case .review: "questionmark.circle"
        case .keep: "play.circle"
        case .protected: "lock.fill"
        }
    }
}

enum PanelActivity: Hashable {
    case running, waiting, idle, unclear

    var title: String {
        switch self {
        case .running: "Çalışıyor"
        case .waiting: "Bekliyor"
        case .idle: "Boşta"
        case .unclear: "Durumu belirsiz"
        }
    }

    var symbol: String {
        switch self {
        case .running: "play.circle.fill"
        case .waiting: "pause.circle"
        case .idle: "moon.zzz"
        case .unclear: "circle.dashed"
        }
    }

    /// One running part makes the whole run; a part that is not known keeps it from being quiet.
    /// nil when nothing is known about any of them.
    static func combined(_ parts: [PanelActivity?]) -> PanelActivity? {
        let known = parts.compactMap { $0 }
        if known.isEmpty { return nil }
        if known.contains(.running) { return .running }
        if known.count < parts.count || known.contains(.unclear) { return .unclear }
        return known.contains(.waiting) ? .waiting : .idle
    }
}

enum PanelIcon: Hashable {
    enum Tint: Hashable { case gray, orange, green, brown, blue, red, indigo }

    case app(path: String)
    case symbol(String, Tint)
}

struct PanelIdentity: Hashable {
    var owner: String
    var project: String?
    var startedBy: String?
    var purpose: String
    var effect: String
    var confidence: Confidence
    /// Only where it tells apart two that would read the same.
    var portHint: Int? = nil
    /// Only for what a Claude Code session left behind.
    var leftover: PanelLeftover? = nil

    /// The short line under a name: project, port and what started it, or what became of that.
    var context: String? {
        let starter = portHint == nil && startedBy != "Siz" && startedBy != owner
            ? startedBy.map { "\($0) başlattı" } : nil
        let parts = [project.map { "\($0) projesi" }, portHint.map { "port \($0)" }, leftover?.label ?? starter]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The same under a name of the user's own, which says that instead; a leftover still says what it is.
    func line(isUserNamed: Bool) -> String? {
        guard isUserNamed else { return context }
        return [userNameMarker, leftover?.label].compactMap { $0 }.joined(separator: " · ")
    }
}

/// How something a Claude Code session started came to be under no session any more. Likely, never
/// certain: so none of it reads as safe to close, and every close says what is not known.
enum PanelLeftover: Hashable {
    /// The Claude Code process that started it is gone. Which session that was cannot be told.
    case orphaned
    /// The session is still open. Its name as the panel shows it, to be shown only; nil when not known.
    case detached(session: String?)

    static let groupName = "Claude oturumlarından kalanlar"
    static let purpose = "Bir Claude Code oturumunun başlattığı, artık hiçbir oturumun altında olmayan süreçler."
    static let effect = "Süreçler tek tek ele alınır."
    static let reason = "Bir Claude Code oturumundan kalmış görünüyorlar; gerekli olup olmadıkları bilinmiyor."

    /// Said on the open card.
    static func note(isLocked: Bool) -> String {
        isLocked ? "Bu süreçler korunuyor; Memory’den kapatılamaz."
            : "Bir Claude Code oturumundan kalmış görünüyorlar. Tek tek inceleyip kapatabilirsiniz; toplu kapatma yok."
    }

    /// Under the name of a row.
    var label: String {
        switch self {
        case .orphaned: "Başlatanı kapandı"
        case .detached(let session): "Oturumu açık, bağı koptu" + (session.map { " · \($0)" } ?? "")
        }
    }

    /// On the detail screen.
    var detail: String {
        switch self {
        case .orphaned: "Bunu başlatan Claude Code süreci artık çalışmıyor. Hangi oturum olduğu bilinmiyor."
        case .detached(let session):
            Self.name(session) + " hâlâ açık, ama bu süreç artık onun altında değil. "
                + "Kapatırsanız o oturumun işi etkilenebilir."
        }
    }

    /// What a close may touch, in its confirmation too.
    var dependency: String {
        switch self {
        case .orphaned:
            "Başlatan Claude Code süreci artık çalışmıyor; başka bir işin buna bağlı olup olmadığı bilinmiyor."
        case .detached(let session): Self.name(session) + " hâlâ açık; bu süreç onun işi olabilir."
        }
    }

    private static func name(_ session: String?) -> String {
        session.map { "“\($0)” oturumu" } ?? "Başlatan oturum"
    }
}

/// What a session's own process adds to a row.
struct PanelSession {
    /// As in Claude's sidebar. To be shown only.
    let title: String?
    let isDesktop: Bool
    let state: PanelActivity
    let stateConfidence: String
    let stateReason: String
    let identificationReason: String
    let projectReason: String
    /// The session's process and everything under it, each once.
    let total: SessionMemory
}

/// What "never suggest" and "snooze" would be about.
struct PanelSubject: Hashable {
    let subject: PreferenceSubject
    /// Reads after nothing: the app's name or the class of task.
    let label: String
}

let userNameMarker = "Sizin verdiğiniz ad"

/// Memory that has kept rising for a while. An observation to read: no judgement, order or close uses it.
struct PanelGrowth: Hashable {
    let rise: UInt64
    /// Awake time over which it rose.
    let seconds: Double

    /// In whole five minutes, and from 55 minutes on an hour, which is as far back as is looked.
    var text: String {
        let minutes = Int(seconds / 300) * 5
        return "Son \(minutes < 55 ? "\(minutes) dakikada" : "1 saatte") +\(PanelFormat.memory(rise)), hâlâ büyüyor"
    }
}

struct PanelProcess: Identifiable {
    let id: ProcessIdentity
    var name: String
    let executable: String
    let path: String
    let bytes: UInt64?
    var cpu: Double?
    let parentPID: pid_t
    let parentName: String
    var identity: PanelIdentity
    var suitability: Suitability
    var reason: String
    /// The existing PID-bound target. nil: nothing may be sent to it.
    var quit: QuitTarget?
    var dependency: String? = nil
    /// Shown as a warning in the confirmation: work seen right now.
    var activeReason: String? = nil
    var activity: PanelActivity? = nil
    var growth: PanelGrowth? = nil
    var isBackground = false
    var isUserNamed = false
    var causesProtection = false
    /// A verified idle utility: the engine can check again, at the request, that it still is one.
    var isPassive = false
    var nameKey: NameKey? = nil
    var subject: PanelSubject? = nil
    var session: PanelSession? = nil
    let detail: ProcessDetailText
    var children: [PanelProcess] = []

    var pid: pid_t { id.pid }
    var held: SessionMemory { SessionMemory([bytes]) }
    var subtree: [PanelProcess] { [self] + children.flatMap(\.subtree) }
}

struct PanelGroup: Identifiable {
    let id: String
    var name: String
    var icon: PanelIcon
    var identity: PanelIdentity
    var quitsAsApp: Bool
    var suitability: Suitability
    var reason: String
    var quit: QuitTarget? = nil
    var isPassive = false
    var dependency: String? = nil
    var activeReason: String? = nil
    var isUserNamed = false
    var protectionNote: String? = nil
    var nameKey: NameKey? = nil
    var subject: PanelSubject? = nil
    /// false for what is only listed on the background screen and found by search.
    var showsCard = true
    /// A card that never stands for its only process, so that the process keeps its own name.
    var keepsRows = false
    var processes: [PanelProcess]

    var allProcesses: [PanelProcess] { processes.flatMap(\.subtree) }
    var held: SessionMemory { SessionMemory(allProcesses.map(\.bytes)) }
    var activity: PanelActivity? { PanelActivity.combined(allProcesses.map(\.activity)) }

    var single: PanelProcess? {
        if keepsRows { return nil }
        let all = allProcesses
        return all.count == 1 ? all.first : nil
    }

    /// Said on the card too, because cards start closed.
    var growthNote: String? {
        if let single { return single.growth?.text }
        let rises = allProcesses.compactMap(\.growth?.rise)
        guard let most = rises.max() else { return nil }
        return "\(rises.count) süreç büyüyor · \(rises.count > 1 ? "en çok " : "")+\(PanelFormat.memory(most))"
    }
}

enum PanelTarget: Hashable {
    case group(String)
    case process(ProcessIdentity)
}

/// One closing target as a suggestion row, a detail screen or a confirmation shows it.
struct TargetInfo: Identifiable {
    let target: PanelTarget
    let title: String
    let icon: PanelIcon
    let held: SessionMemory
    let suitability: Suitability
    let reason: String
    let identity: PanelIdentity
    let isUserNamed: Bool
    let activity: PanelActivity?
    let quit: QuitTarget?
    let dependency: String?
    let activeReason: String?
    let nameKey: NameKey?
    let subject: PanelSubject?
    /// Only for a target that is one process.
    let technical: PanelProcess?
    var isPassive = false
    var growthNote: String? = nil

    var id: PanelTarget { target }
    /// A session holds more than the process a close is sent to: a figure for that process says so.
    var isMainProcessOnly: Bool { (technical?.session?.total.count ?? 0) > 1 }
    /// Under the effect on the detail screen: what a close may touch, or for the leftovers' card,
    /// which has no close, what is not known of them.
    var effectNote: String? {
        if quit != nil { return dependency }
        return target == .group(PanelBuilder.leftoverGroupID) ? reason : nil
    }
}

/// What a confirmation has to warn about. Read when it is asked, and again when it is answered.
struct QuitRisk: Equatable {
    var isPassive = false
    var inFront = false
    /// Came to the front after it was asked about.
    var usedSince = false
    var isRunning = false
    var activeReason: String? = nil
    var isUnclear = false
    /// Claude sessions seen at work; only for the Claude application.
    var activeSessions = 0
    /// What is under a single process. An app's helpers come and go on their own.
    var started: Set<ProcessIdentity> = []

    init() {}

    init(_ info: TargetInfo, inFront: Bool, usedSince: Bool = false, activeSessions: Int = 0) {
        isPassive = info.isPassive && !inFront
        self.inFront = inFront
        self.usedSince = usedSince
        isRunning = info.activity == .running
        activeReason = info.activeReason
        isUnclear = info.activity == .unclear
        self.activeSessions = activeSessions
        if case .process? = info.quit?.route {
            started = Set((info.technical?.children.flatMap(\.subtree) ?? []).map(\.id))
        }
    }

    /// What is true now that the question did not warn about. Empty: it can be acted on.
    func news(since shown: QuitRisk) -> [String] {
        var news: [String] = []
        if inFront && !shown.inFront { news.append("Şu an ön planda.") }
        else if usedSince && !shown.inFront { news.append("Onay açıkken kullanıldı.") }
        if isRunning && !shown.isRunning { news.append("Bir iş başladı.") }
        else if let activeReason, shown.activeReason == nil, !shown.isRunning { news.append(activeReason) }
        if isUnclear && !shown.isUnclear && !shown.isRunning {
            news.append("Bir iş yapıp yapmadığı artık belirlenemiyor.")
        }
        if activeSessions > shown.activeSessions {
            news.append("En az \(activeSessions) Claude oturumunda aktif görev görünüyor.")
        }
        if !started.isSubset(of: shown.started) { news.append("Yeni bir alt süreç başlattı.") }
        if news.isEmpty && shown.isPassive && !isPassive { news.append("Artık boşta görünmüyor.") }
        return news
    }

    /// Everything warned about so far, so that something flickering is asked about once.
    func merged(with other: QuitRisk) -> QuitRisk {
        var result = self
        result.isPassive = isPassive && other.isPassive
        result.inFront = inFront || other.inFront
        result.usedSince = false
        result.isRunning = isRunning || other.isRunning
        result.activeReason = activeReason ?? other.activeReason
        result.isUnclear = isUnclear || other.isUnclear
        result.activeSessions = max(activeSessions, other.activeSessions)
        result.started = started.union(other.started)
        return result
    }
}

/// A second look at a target, taken when its confirmation is answered.
struct QuitReading {
    /// nil: it is no longer there.
    var info: TargetInfo?
    var inFront = false
    var usedSince = false
    var activeSessions = 0
}

struct PanelSuggestion: Identifiable {
    let target: PanelTarget
    let suitability: Suitability
    let reason: String
    let held: SessionMemory
    /// Too little to matter much; shown folded away.
    let isSmall: Bool

    var id: PanelTarget { target }
}

/// How the Öneriler tab folds the suggestions. Each one is in exactly one list, in the engine's order.
struct SuggestionSections {
    var review: [PanelSuggestion] = []
    /// Behind "Tümünü göster": the small ones and what comes after the limit.
    var moreReview: [PanelSuggestion] = []
    var safe: [PanelSuggestion] = []
    var smallSafe: [PanelSuggestion] = []

    init(_ all: [PanelSuggestion]) {
        for suggestion in all {
            if suggestion.suitability == .safe {
                if suggestion.isSmall { smallSafe.append(suggestion) } else { safe.append(suggestion) }
            } else if !suggestion.isSmall, review.count < PanelBuilder.reviewLimit {
                review.append(suggestion)
            } else {
                moreReview.append(suggestion)
            }
        }
    }
}

struct PanelData {
    var groups: [PanelGroup]
    var suggestions: [PanelSuggestion]
    var preferences = ScoringPreferences()

    var sortedCards: [PanelGroup] {
        groups.filter(\.showsCard).map { (group: $0, bytes: $0.held.measured) }
            .sorted { $0.bytes > $1.bytes }.map(\.group)
    }

    /// The background screen: every process that is not a card's main one, however little it holds.
    var background: [(process: PanelProcess, group: PanelGroup)] {
        groups.flatMap { group in group.allProcesses.filter(\.isBackground).map { (process: $0, group: group) } }
            .sorted { $0.process.bytes ?? 0 > $1.process.bytes ?? 0 }
    }

    /// What a close request would act on as it is now: the whole group for an app.
    func current(_ quit: QuitTarget) -> TargetInfo? {
        if case .application = quit.route {
            return groups.first { $0.quit == quit }.map { info(for: $0) }
        }
        for group in groups {
            if let process = group.allProcesses.first(where: { $0.quit == quit }) {
                return info(for: process, in: group)
            }
        }
        return nil
    }

    func info(_ target: PanelTarget) -> TargetInfo? {
        for group in groups {
            if target == .group(group.id) { return info(for: group) }
            if case .process(let id) = target, let process = group.allProcesses.first(where: { $0.id == id }) {
                return info(for: process, in: group)
            }
        }
        return nil
    }

    func group(of target: PanelTarget) -> PanelGroup? {
        groups.first { group in
            switch target {
            case .group(let id): group.id == id
            case .process(let id): group.allProcesses.contains { $0.id == id }
            }
        }
    }

    func info(for group: PanelGroup) -> TargetInfo {
        if let single = group.single { return info(for: single, in: group) }
        return TargetInfo(target: .group(group.id), title: group.name, icon: group.icon, held: group.held,
                          suitability: group.suitability, reason: group.reason, identity: group.identity,
                          isUserNamed: group.isUserNamed, activity: group.activity, quit: group.quit,
                          dependency: group.dependency, activeReason: group.activeReason, nameKey: group.nameKey,
                          subject: group.subject, technical: nil, isPassive: group.isPassive,
                          growthNote: group.growthNote)
    }

    /// The gain of a process is its own memory only: what it started may stay open.
    func info(for process: PanelProcess, in group: PanelGroup) -> TargetInfo {
        TargetInfo(target: .process(process.id), title: process.name, icon: group.icon, held: process.held,
                   suitability: process.suitability, reason: process.reason, identity: process.identity,
                   isUserNamed: process.isUserNamed, activity: process.activity, quit: process.quit,
                   dependency: process.dependency, activeReason: process.activeReason, nameKey: process.nameKey,
                   subject: process.subject, technical: process, isPassive: process.isPassive,
                   growthNote: process.growth?.text)
    }
}

/// Used memory over the last half hour, for the small line. Kept in memory only.
struct MemoryHistory {
    struct Point: Equatable {
        let date: Date
        let used: UInt64
    }

    static let span = 1_800.0
    /// Seconds between kept points.
    static let spacing = 55.0
    /// A longer hole, as after sleep, breaks the line instead of being drawn across.
    static let gap = 150.0

    private(set) var points: [Point] = []

    mutating func record(_ used: UInt64?, at date: Date) {
        points.removeAll { date.timeIntervalSince($0.date) > Self.span || $0.date > date }
        guard let used else { return }
        if let last = points.last, date.timeIntervalSince(last.date) < Self.spacing { return }
        points.append(Point(date: date, used: used))
    }

    var segments: [[Point]] {
        points.reduce(into: []) { segments, point in
            if let last = segments.last?.last, point.date.timeIntervalSince(last.date) <= Self.gap {
                segments[segments.count - 1].append(point)
            } else {
                segments.append([point])
            }
        }
    }
}
