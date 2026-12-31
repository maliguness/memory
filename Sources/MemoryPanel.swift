import SwiftUI

/// Concept 3.2. Draws no background: the panel window provides the material.
struct MemoryPanel: View {
    @Bindable var state: PanelState
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var pidNote: String?

    /// With nothing to suggest the main screen takes only the height of its content.
    private var isCompact: Bool {
        state.tab == .suggestions && state.detail == nil && !state.showsSettings && !state.showsBackground
            && !state.showsSearch && !state.hasSuggestions && state.idleSessions.isEmpty && state.pending == nil
    }

    var body: some View {
        ZStack(alignment: .top) {
            screen
                .disabled(state.pending != nil)
                .accessibilityHidden(state.pending != nil)
            if let pending = state.pending {
                Color.black.opacity(0.18)
                    .onTapGesture { state.pending = nil }
                    .accessibilityHidden(true)
                PanelConfirmation(pending: pending, state: state)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(width: PanelState.size.width)
        .fixedSize(horizontal: false, vertical: isCompact)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if isCompact { state.panelHeight = height }
        }
        .onChange(of: isCompact, initial: true) {
            if !isCompact { state.panelHeight = PanelState.size.height }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .clipShape(.rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.primary.opacity(contrast == .increased ? 0.6 : 0.12))
                .allowsHitTesting(false)
        }
        .environment(\.locale, PanelFormat.locale)
        .environment(\.hoverEpoch, state.hoverEpoch)
    }

    @ViewBuilder private var screen: some View {
        VStack(spacing: 0) {
            if let target = state.detail, let data = state.data, let info = data.info(target) {
                PanelDetail(info: info, state: state).id(target)
            } else if state.showsSettings {
                PanelSettings(state: state)
            } else if state.showsBackground {
                backgroundScreen
            } else {
                mainScreen
            }
            NoticeBar(state: state)
        }
    }

    // MARK: Main screen

    @ViewBuilder private var mainScreen: some View {
        HStack(spacing: 6) {
            Text("Memory")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            HeaderButton(symbol: "magnifyingglass", label: state.showsSearch ? "Aramayı kapat" : "Ara") {
                state.toggleSearch()
            }
            HeaderButton(symbol: "gearshape", label: "Ayarlar") { state.showsSettings = true }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 7)
        .padding(.bottom, 3)

        if state.showsSearch {
            SearchField(text: $state.search)
                .hybridSurface()
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
        } else {
            StatusCard(memory: state.memory, history: state.history,
                       chipTemperature: state.chipTemperature)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            Picker("Görünüm", selection: $state.tab) {
                Text("Öneriler").tag(PanelState.Tab.suggestions)
                Text("Uygulamalar").tag(PanelState.Tab.applications)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .segmentHover(selected: state.tab == .suggestions ? 0 : 1)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
        if state.data?.preferences.readable == false {
            RiskNote(text: "Tercihlerin okunamıyor; güvenli öneri yapılmıyor. Ayarlar’dan tümünü sıfırlayabilirsiniz.")
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
        }
        Divider()

        if isCompact {
            VStack(spacing: 6) {
                if state.data != nil { topStrip }
                quietMessage
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        } else if state.data == nil {
            ProgressView("Süreçler ölçülüyor…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // Lazy, so that only the rows in view are drawn. An app card is spread over several
                    // items of this stack, which then spaces itself.
                    LazyVStack(alignment: .leading, spacing: showsApplications ? 0 : 5) {
                        if state.isSearching {
                            searchResults
                        } else if state.tab == .suggestions || state.showsSearch {
                            suggestions
                        } else {
                            applications
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .onChange(of: state.scrollTarget, initial: true) { _, target in
                    if let target { proxy.scrollTo(target, anchor: .top) }
                }
            }
        }
    }

    private var showsApplications: Bool {
        !state.isSearching && state.tab == .applications && !state.showsSearch
    }

    /// Answers "what holds the most" in one line.
    private var topStrip: some View {
        let top = (state.data?.sortedCards ?? []).prefix(3)
        return Button { state.tab = .applications } label: {
            HStack(spacing: 8) {
                Text("En çok").font(.caption).foregroundStyle(.secondary)
                ForEach(top) { group in
                    HStack(spacing: 3) {
                        PanelIconView(icon: group.icon, size: 16)
                        Text(PanelFormat.memory(group.held)).font(.caption.weight(.semibold)).monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .hybridSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10))
        .accessibilityLabel("En çok bellek kullananlar: "
            + top.map { "\($0.name) \(PanelFormat.memory($0.held))" }.joined(separator: ", "))
        .accessibilityHint("Uygulamalar sekmesini açar")
    }

    private var quietMessage: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.memory?.pressure == .normal ? "Bir şey yapmanız gerekmiyor" : "Şu an önerim yok")
                    .font(.headline)
                Text("Uygulamalarınızı Uygulamalar sekmesinde görebilirsiniz.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .accessibilityElement(children: .combine)
    }

    // MARK: Suggestions

    /// What could free memory comes first; what holds little, and review ones past the first few, fold.
    @ViewBuilder private var suggestions: some View {
        topStrip
        let idle = state.idleSessions
        if !idle.isEmpty {
            idleSessions(idle)
        }
        if !state.hasSuggestions {
            if idle.isEmpty { quietMessage }
        } else {
            let sections = state.sections
            if !sections.review.isEmpty || !sections.moreReview.isEmpty {
                sectionTitle("Bellek açabilecek adaylar", hint: "önce bakın", symbol: "questionmark.circle",
                             color: .orange)
                ForEach(sections.review) { suggestionCard($0) }
                if !sections.moreReview.isEmpty {
                    moreReviewToggle(hidden: sections.moreReview.count)
                    ForEach(state.openedReview) { suggestionCard($0) }
                }
            }
            if !sections.safe.isEmpty {
                TierHeader(tier: .safe).padding(.top, 3)
                ForEach(sections.safe) { suggestionCard($0) }
            }
            if !sections.smallSafe.isEmpty {
                smallSafe(sections.smallSafe)
            }
            Text("Rakamlar şu anki kullanımdır. Kapatınca boşalan bellek farklı olabilir.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }

    @ViewBuilder private func idleSessions(_ sessions: [PanelProcess]) -> some View {
        sectionTitle("Boşta Claude oturumları", hint: "kapatmayı siz yaparsınız", symbol: "moon.zzz", color: .blue)
        ForEach(sessions) { idleCard($0) }
        VStack(alignment: .leading, spacing: 3) {
            Text("PID’i kopyalayın, Etkinlik Monitörü’nde arayın ve süreci kapatın. O oturumda süren iş kesilir.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Etkinlik Monitörü’nü aç") { state.actions.openActivityMonitor() }
                    .controlSize(.small)
                    .hoverHighlight()
                if let pidNote {
                    Text(pidNote).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.bottom, 3)
    }

    private func idleCard(_ process: PanelProcess) -> some View {
        let total = process.session?.total
        let memory = total.map { "\(PanelFormat.memory($0)) · \($0.count) süreç" }
            ?? PanelFormat.memory(process.held)
        return HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(process.name).font(.callout.weight(.semibold)).lineLimit(2)
                if let project = process.identity.project { ProjectTag(name: project) }
                Text("PID \(String(process.pid)) · \(memory)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("PID’i kopyala") {
                pidNote = state.actions.copyPID(process.id)
                    ? "PID \(process.pid) kopyalandı."
                    : "Süreç değişti veya kapandı."
            }
            .controlSize(.small)
            .hoverHighlight()
            .accessibilityLabel("\(process.name): PID’i kopyala")
            Button("İncele") { state.detail = .process(process.id) }
                .controlSize(.small)
                .hoverHighlight()
                .accessibilityLabel("\(process.name): incele")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .hybridSurface()
    }

    private func sectionTitle(_ title: String, hint: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold))
            Text("· " + hint).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 3)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func suggestionCard(_ suggestion: PanelSuggestion) -> some View {
        if let info = state.data?.info(suggestion.target) {
            let safe = suggestion.suitability == .safe
            HStack(spacing: 9) {
                PanelIconView(icon: info.icon, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    // The project tag moves below when it does not fit; the title is not cut.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            suggestionTitle(info).fixedSize()
                            if let project = info.identity.project { ProjectTag(name: project) }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            suggestionTitle(info)
                            if let project = info.identity.project { ProjectTag(name: project) }
                        }
                    }
                    Text(suggestion.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text((info.isMainProcessOnly ? "Ana süreç " : "")
                             + "\(PanelFormat.memory(suggestion.held)) kullanıyor")
                            .font(.caption)
                            .monospacedDigit()
                        if let activity = info.activity { ActivityBadge(activity: activity) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    if safe { state.requestQuit(info) } else { state.detail = info.target }
                } label: {
                    Text(safe ? "Kapat" : "İncele").frame(width: 44)
                }
                .controlSize(.small)
                .hoverHighlight()
                .disabled(safe && state.isQuitting)
                .accessibilityLabel("\(info.title): \(safe ? "kapat" : "incele")")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .hybridSurface()
        }
    }

    /// Stays where it is when opened: the other candidates appear under it.
    private func moreReviewToggle(hidden: Int) -> some View {
        Button { state.showsAllReview.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(state.showsAllReview ? 90 : 0))
                    .foregroundStyle(.secondary)
                Text(state.showsAllReview ? "Daha az göster" : "Tümünü göster (\(hidden) gizli)")
                    .font(.subheadline)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .hybridSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10))
        .accessibilityLabel(state.showsAllReview ? "Daha az inceleme adayı göster"
            : "Tümünü göster, \(hidden) inceleme adayı gizli")
    }

    private func suggestionTitle(_ info: TargetInfo) -> some View {
        Text(info.title).fontWeight(.medium).lineLimit(1)
    }

    private func smallSafe(_ items: [PanelSuggestion]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { state.showsSmallSafe.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(state.showsSmallSafe ? 90 : 0))
                        .foregroundStyle(.secondary)
                    Text("Güvenli ama küçük (\(items.count))").font(.subheadline)
                    Text("· az yer tutuyorlar").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            // Past the label to the edges of its card.
            .buttonStyle(.hover(radius: 10, x: 10))
            .accessibilityLabel("Güvenli ama küçük adaylar, \(items.count) uygulama")
            .accessibilityValue(state.showsSmallSafe ? "açık" : "kapalı")
            if state.showsSmallSafe {
                ForEach(items) { suggestion in
                    if let info = state.data?.info(suggestion.target) {
                        HStack(spacing: 8) {
                            PanelIconView(icon: info.icon, size: 20)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(info.title).font(.callout)
                                Text(suggestion.reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(PanelFormat.memory(suggestion.held)).font(.caption).monospacedDigit()
                            Button { state.requestQuit(info) } label: {
                                Text("Kapat").frame(width: 44)
                            }
                            .controlSize(.small)
                            .hoverHighlight()
                            .disabled(state.isQuitting)
                            .accessibilityLabel("\(info.title): kapat")
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .hybridSurface()
    }

    // MARK: Applications

    private var backgroundEntries: [(process: PanelProcess, group: PanelGroup)] {
        state.data?.background ?? []
    }

    /// The cards as a flat list: each head and each of its rows is its own item, so that an open card
    /// builds only the rows in view. A lazy stack inside the card would not scroll to its end.
    private enum CardPart: Identifiable {
        case head(PanelGroup, rows: Int, gap: CGFloat)
        case row(PanelGroup, PanelProcess, depth: Int, isLast: Bool, gap: CGFloat)

        enum ID: Hashable {
            case head(String)
            case row(String, ProcessIdentity)
        }

        var id: ID {
            switch self {
            case .head(let group, _, _): .head(group.id)
            case .row(let group, let process, _, _, _): .row(group.id, process.id)
            }
        }
    }

    private func parts(of cards: [PanelGroup]) -> [CardPart] {
        cards.enumerated().flatMap { index, group -> [CardPart] in
            // The space between cards, under each but the last: a scroll to a card then meets its top.
            let gap: CGFloat = index == cards.count - 1 ? 0 : 5
            let rows = isExpanded(group) ? state.tree(of: group) : []
            return [.head(group, rows: rows.count, gap: gap)] + rows.enumerated().map { row, entry in
                .row(group, entry.process, depth: entry.depth, isLast: row == rows.count - 1, gap: gap)
            }
        }
    }

    private func isExpanded(_ group: PanelGroup) -> Bool {
        group.single == nil && state.expandedGroups.contains(group.id)
    }

    @ViewBuilder private var applications: some View {
        let count = backgroundEntries.count
        let cards = state.data?.sortedCards ?? []
        let largest = max(1, cards.map(\.held.measured).max() ?? 1)
        if let summary = state.suggestionSummary { suggestionLink(summary) }
        Button { state.showsBackground = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.2").foregroundStyle(.secondary).frame(width: 20)
                Text("Arka plan işlemleri").fontWeight(.medium)
                Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .hybridSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10))
        .accessibilityLabel("Arka plan işlemleri, \(count) tane")
        .padding(.bottom, cards.isEmpty ? 0 : 5)
        ForEach(parts(of: cards)) { part in
            switch part {
            case .head(let group, let rows, let gap):
                appCardHead(group, largest: largest)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                    .padding(.bottom, rows == 0 ? 6 : 0)
                    .hybridSurface(top: true, bottom: rows == 0)
                    .padding(.bottom, rows == 0 ? gap : 0)
                    .id(group.id)
            case .row(let group, let process, let depth, let isLast, let gap):
                processRow(process, in: group, depth: depth, indented: true, showsOwner: false)
                    .padding(.horizontal, 8)
                    .padding(.bottom, isLast ? 6 : 0)
                    .hybridSurface(top: false, bottom: isLast)
                    .padding(.bottom, isLast ? gap : 0)
            }
        }
    }

    /// Only opens the other tab.
    private func suggestionLink(_ summary: String) -> some View {
        Button { state.tab = .suggestions } label: {
            HStack(spacing: 8) {
                Image(systemName: "lightbulb").foregroundStyle(.secondary).frame(width: 20)
                Text("Öneriler").fontWeight(.medium)
                Text(summary).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .hybridSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(radius: 10))
        .accessibilityLabel("Öneriler: " + summary.replacingOccurrences(of: " · ", with: ", "))
        .accessibilityHint("Öneriler sekmesini açar")
        .padding(.bottom, 5)
    }

    private func projects(of group: PanelGroup) -> [String] {
        var seen: [String] = []
        for process in group.allProcesses {
            if let project = process.identity.project, !seen.contains(project) { seen.append(project) }
        }
        return seen
    }

    @ViewBuilder private func appCardHead(_ group: PanelGroup, largest: UInt64) -> some View {
        if let data = state.data {
            let single = group.single
            let info = single.map { data.info(for: $0, in: group) } ?? data.info(for: group)
            let expanded = isExpanded(group)
            let names = projects(of: group)
            let note = group.protectionNote
                ?? (group.isUserNamed ? userNameMarker : nil)
                ?? (group.identity.confidence == .unknown ? "Ne olduğu belli değil" : nil)
            let activity = group.activity
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    DisclosureChevron(isExpanded: single == nil ? expanded : nil, name: group.name) {
                        state.toggle(group: group.id)
                    }
                    PanelIconView(icon: group.icon, size: 28)
                    Button { state.detail = info.target } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name).fontWeight(.medium).lineLimit(1)
                                HStack(spacing: 6) {
                                    if let activity { ActivityBadge(activity: activity) }
                                    if names.count == 1 { ProjectTag(name: names[0]) }
                                }
                                if names.count > 1 {
                                    HStack(spacing: 4) {
                                        ForEach(names.prefix(2), id: \.self) { ProjectTag(name: $0) }
                                        if names.count > 2 { Text("+\(names.count - 2)").font(.caption) }
                                    }
                                }
                                if let note {
                                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if let growth = info.growthNote { growthLine(growth) }
                            }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(PanelFormat.memory(group.held)).monospacedDigit()
                                MemoryBar(fraction: Double(group.held.measured) / Double(largest),
                                          color: .secondary, height: 3)
                                    .frame(width: 48)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(x: 4, y: 2))
                    .accessibilityLabel([group.name, "\(PanelFormat.memory(group.held)) kullanıyor", activity?.title,
                                         names.isEmpty ? nil : "proje " + names.joined(separator: ", "), note,
                                         info.growthNote]
                        .compactMap { $0 }.joined(separator: ", "))
                    .accessibilityHint("Ayrıntıları açar")
                    if group.protectionNote != nil {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                            .help(group.reason)
                            .accessibilityLabel(group.reason)
                    } else if group.quitsAsApp || single != nil {
                        QuitIconButton(info: info, state: state)
                    } else {
                        Color.clear.frame(width: 24, height: 1)
                    }
                }
                if expanded {
                    Divider().padding(.vertical, 5)
                    if group.protectionNote != nil, group.allProcesses.contains(where: \.causesProtection) {
                        Label(group.reason, systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 3)
                    } else if group.protectionNote == nil, !group.quitsAsApp {
                        Text(group.id == PanelBuilder.leftoverGroupID
                             ? PanelLeftover.note(isLocked: group.suitability == .protected)
                             : group.processes.allSatisfy { $0.quit == nil }
                             ? "Oturumlar Memory’den kapatılamaz; Claude’da arşivleyebilirsiniz."
                             : "Parçaları tek tek kapatabilirsiniz.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 3)
                    }
                }
            }
        }
    }

    /// In the colour of the other small lines: it is no warning.
    private func growthLine(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "chart.line.uptrend.xyaxis")
            Text(text).lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func processRow(_ process: PanelProcess, in group: PanelGroup, depth: Int, indented: Bool,
                            showsOwner: Bool) -> some View {
        let hasChildren = indented && !process.children.isEmpty
        // The project has its own tag, so the text carries only the port and what started it.
        var identity = process.identity
        identity.project = nil
        // A session with processes of its own states one figure: theirs and its own together.
        let total = process.session.flatMap { $0.total.count > 1 ? $0.total : nil }
        let memory = PanelFormat.memory(total ?? process.held)
        let extra = [showsOwner && group.showsCard && group.name != process.name ? group.name : nil,
                     identity.line(isUserNamed: process.isUserNamed),
                     state.isSearchingByPID ? "PID \(process.pid)" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            DisclosureChevron(isExpanded: hasChildren ? !state.collapsed.contains(process.id) : nil,
                              name: process.name) { state.toggle(process.id) }
            Button { state.detail = .process(process.id) } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(process.name).font(.callout).lineLimit(1)
                        HStack(spacing: 6) {
                            if let activity = process.activity { ActivityBadge(activity: activity) }
                            if let project = process.identity.project { ProjectTag(name: project) }
                        }
                        if !extra.isEmpty {
                            Text(extra).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let growth = process.growth { growthLine(growth.text) }
                        if process.causesProtection {
                            Label("Kapatmayı engelleyen iş", systemImage: "lock.fill")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(memory).font(.callout).monospacedDigit()
                        if total != nil { Text("toplam").font(.caption2) }
                    }
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(x: 4, y: 2))
            .accessibilityLabel([process.name, "\(total == nil ? "" : "oturum toplamı ")\(memory) kullanıyor",
                                 process.activity?.title, process.identity.project.map { "proje \($0)" },
                                 extra.isEmpty ? nil : extra, process.growth?.text,
                                 process.causesProtection ? "kapatmayı engelleyen iş" : nil]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Ayrıntıları açar")
            if let info = state.data?.info(for: process, in: group) {
                QuitIconButton(info: info, state: state)
            }
        }
        .padding(.leading, indented ? 12 + CGFloat(min(depth, 5)) * 14 : 0)
        .padding(.vertical, 3)
    }

    @ViewBuilder private var searchResults: some View {
        let results = state.searchResults()
        if results.isEmpty {
            Text("Eşleşen bir şey yok.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding()
        }
        ForEach(results, id: \.process.id) { entry in
            processRow(entry.process, in: entry.group, depth: 0, indented: false, showsOwner: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .hybridSurface()
        }
    }

    // MARK: Background

    @ViewBuilder private var backgroundScreen: some View {
        PanelNavigationBar(title: "Arka plan işlemleri", state: state)
        Divider()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                Text("Penceresi olmayan veya bir uygulamaya yardım eden işler.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(backgroundEntries, id: \.process.id) { entry in
                    processRow(entry.process, in: entry.group, depth: 0, indented: false, showsOwner: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .hybridSurface()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}
