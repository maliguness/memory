import SwiftUI

// Detail, confirmation and settings screens of the panel.

struct PanelNavigationBar: View {
    let title: String
    let state: PanelState

    var body: some View {
        HStack {
            Button { state.back() } label: {
                Label("Geri", systemImage: "chevron.left").contentShape(Rectangle())
            }
            .buttonStyle(.hover(x: 6, y: 4))
            .foregroundStyle(.secondary)
            .frame(width: 60, alignment: .leading)
            Spacer()
            Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Color.clear.frame(width: 60, height: 1)
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }
}

private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 4, content: content)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .hybridSurface()
}

struct PanelDetail: View {
    let info: TargetInfo
    let state: PanelState
    @State private var showsTechnical: Bool
    @State private var openFiles: String?
    @State private var copyNote: String?

    init(info: TargetInfo, state: PanelState, showsTechnical: Bool = false) {
        self.info = info
        self.state = state
        _showsTechnical = State(initialValue: showsTechnical)
    }

    private var session: PanelSession? { info.technical?.session }

    private var memoryNote: String? {
        guard session != nil else {
            return "Şu an \(PanelFormat.memory(info.held)) kullanıyor. Kapatınca boşalan bellek farklı olabilir."
        }
        guard info.quit != nil else { return nil }
        return info.isMainProcessOnly
            ? "Yalnız ana süreç kapatılır; başlattıkları açık kalabilir. Boşalan bellek oturum belleğinden az olabilir."
            : "Kapatınca boşalan bellek farklı olabilir."
    }

    var body: some View {
        let identity = info.identity
        VStack(spacing: 0) {
            PanelNavigationBar(title: "Ayrıntılar", state: state)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        PanelIconView(icon: info.icon, size: 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(info.title).font(.title3.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if let line = identity.line(isUserNamed: info.isUserNamed) {
                                Text(line).font(.caption).foregroundStyle(.secondary)
                            }
                            if let activity = info.activity { ActivityBadge(activity: activity) }
                        }
                    }
                    .padding(.bottom, 2)

                    if info.activity == .running, info.quit != nil {
                        RiskNote(text: "Şu an bir iş sürüyor. Kapatırsanız yarıda kalabilir.")
                    }

                    if identity.confidence == .unknown {
                        card {
                            Text("Bunun ne olduğu belirlenemedi.").fontWeight(.medium)
                            if let key = info.nameKey { UserNameEditor(info: info, key: key, state: state) }
                        }
                    }
                    card {
                        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 5) {
                            row("Uygulama", identity.owner)
                            if info.isUserNamed, let title = session?.title { row("Claude’daki başlık", title) }
                            row("Proje", identity.project ?? "Belirlenemedi")
                            row("Başlatan", identity.startedBy ?? "Belirlenemedi")
                            row("Ne için", identity.purpose)
                            if let openFiles { row("Açık dosyalar", openFiles) }
                        }
                    }
                    if let session { sessionCard(session) }
                    if let leftover = identity.leftover {
                        card {
                            Text("Claude oturumu bağı").font(.caption).foregroundStyle(.secondary)
                            Text(leftover.detail).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    card {
                        Text(info.quit == nil ? "Neden kapatılamıyor?" : "Kapatırsanız")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(identity.effect).fixedSize(horizontal: false, vertical: true)
                        if let note = info.effectNote {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    card {
                        ConfidenceLabel(confidence: identity.confidence)
                        SuitabilityLabel(suitability: info.suitability)
                        // A session states one figure, its total, in its own card above.
                        if let note = memoryNote {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let growth = info.growthNote {
                        card {
                            Text("Bellek eğilimi").font(.caption).foregroundStyle(.secondary)
                            Text(growth).fixedSize(horizontal: false, vertical: true)
                            Text("Yalnızca bir gözlem: sorun olduğunu göstermez ve kapatma değerlendirmesini değiştirmez.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if identity.confidence != .unknown, let key = info.nameKey {
                        card { UserNameEditor(info: info, key: key, state: state) }
                    }
                    if info.quit != nil, let subject = info.subject { preferenceCard(subject) }
                    if let process = info.technical {
                        card {
                            DisclosureGroup("Teknik ayrıntılar", isExpanded: $showsTechnical) {
                                technical(process)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 4)
                            }
                            .font(.callout)
                        }
                    }
                }
                .padding(12)
            }
            if session != nil || info.quit != nil {
                Divider()
                HStack {
                    if let process = info.technical, session != nil {
                        Button("PID’i kopyala") { copy(process) }.hoverHighlight()
                        Button("Etkinlik Monitörü’nü aç") { state.actions.openActivityMonitor() }.hoverHighlight()
                    }
                    Spacer()
                    if info.quit != nil {
                        Button("Kapat…", role: .destructive) { state.requestQuit(info) }
                            .hoverHighlight()
                            .disabled(state.isQuitting)
                            .accessibilityLabel("\(info.title): kapat")
                    }
                }
                .padding(12)
            }
            if let copyNote {
                Text(copyNote).font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
            }
        }
        .font(.callout)
        .task {
            if let process = info.technical { openFiles = state.actions.openFiles(process.id) }
        }
    }

    private func sessionCard(_ session: PanelSession) -> some View {
        card {
            Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 5) {
                row("Ana PID", info.technical.map { String($0.pid) } ?? "—")
                row("Durum", "\(session.state.title) · güven: \(session.stateConfidence)")
                row("Oturum belleği", "\(PanelFormat.memory(session.total)) · \(session.total.count) süreç birlikte")
            }
            Text(session.stateReason)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(session.identificationReason + " " + session.projectReason)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// PIDs, paths and copying. A session lists everything under it, each with its own memory.
    private func technical(_ process: PanelProcess) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(process.executable) · PID \(String(process.pid)) · CPU \(process.cpu.map(PanelFormat.cpu) ?? "—")")
                Text("Üst süreç: \(process.parentName) (\(String(process.parentPID)))")
                Text(process.path).truncationMode(.middle)
            }
            .lineLimit(1)
            .textSelection(.enabled)
            .accessibilityElement(children: .combine)
            if session == nil {
                HStack {
                    Button("Ayrıntıları kopyala") { copy(process) }.hoverHighlight()
                    Button("Etkinlik Monitörü’nü aç") { state.actions.openActivityMonitor() }.hoverHighlight()
                }
                .controlSize(.small)
            } else if !process.children.isEmpty {
                Divider()
                HStack(spacing: 6) {
                    Text("Ana süreç · PID \(String(process.pid))")
                    Spacer(minLength: 4)
                    Text(PanelFormat.memory(process.held))
                }
                .accessibilityElement(children: .combine)
                Text("Alt süreçler")
                ForEach(process.children.flatMap(\.subtree)) { child in
                    HStack(spacing: 6) {
                        Text("\(child.name) · PID \(String(child.pid))").lineLimit(1)
                        Spacer(minLength: 4)
                        Text(PanelFormat.memory(child.held))
                        Button { copy(child) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.hover(x: 3, y: 3))
                            .help("Ayrıntıları kopyala")
                            .accessibilityLabel("\(child.name), PID \(child.pid): ayrıntıları kopyala")
                    }
                }
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func copy(_ process: PanelProcess) {
        copyNote = state.actions.copy(process.id, process.detail)
            ? "PID \(process.pid) ayrıntıları kopyalandı."
            : "Süreç değişti veya kapandı; kopyalanmadı."
    }

    private func preferenceCard(_ subject: PanelSubject) -> some View {
        let preferences = state.data?.preferences
        return card {
            Text("Öneriler").font(.caption).foregroundStyle(.secondary)
            if preferences?.never.contains(subject.subject) == true {
                Text("\(subject.label) önerilerde gösterilmiyor.").fixedSize(horizontal: false, vertical: true)
                Button("Yeniden öner") { state.actions.setNeverSuggest(false, subject.subject) }.controlSize(.small).hoverHighlight()
            } else if preferences?.snoozed.contains(subject.subject) == true {
                Text("\(subject.label) için öneriler ertelendi.").fixedSize(horizontal: false, vertical: true)
                Button("Ertelemeyi kaldır") { state.actions.snooze(subject.subject, nil) }.controlSize(.small).hoverHighlight()
            } else {
                Text("\(subject.label) için:").fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Asla önerme") { state.actions.setNeverSuggest(true, subject.subject) }.hoverHighlight()
                    Menu("Ertele") {
                        ForEach([("1 saat", 3_600.0), ("1 gün", 86_400), ("1 hafta", 604_800)], id: \.0) { item in
                            Button(item.0) {
                                state.actions.snooze(subject.subject, Date().addingTimeInterval(item.1))
                            }
                        }
                    }
                    .fixedSize()
                    .hoverHighlight()
                }
                .controlSize(.small)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.leading)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A name of the user's own. It is not evidence of anything, and starts empty: never with a title.
struct UserNameEditor: View {
    let info: TargetInfo
    let key: NameKey
    let state: PanelState
    @State private var isEditing = false
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if isEditing {
                TextField("Örneğin: Yedekleme aracı", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                    .accessibilityLabel("Bu süreç için ad")
                HStack {
                    Button("Vazgeç") { isEditing = false }.hoverHighlight()
                    Button("Kaydet", action: save)
                        .hoverHighlight()
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
                note
            } else if info.isUserNamed {
                Label(userNameMarker, systemImage: "pencil").font(.caption.weight(.semibold))
                HStack {
                    Button("Değiştir…", action: edit).hoverHighlight()
                    Button("Adı kaldır") { state.actions.setName(nil, key) }.hoverHighlight()
                }
                .controlSize(.small)
                note
            } else {
                Button("Ad ver…", action: edit).controlSize(.small).hoverHighlight()
            }
        }
    }

    private var note: some View {
        Text("Sonraki çalıştırmalarda da hatırlanır. Kapatma değerlendirmesini değiştirmez.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func edit() {
        draft = info.isUserNamed ? info.title : ""
        isEditing = true
    }

    private func save() {
        state.actions.setName(draft, key)
        isEditing = false
    }
}

struct PanelConfirmation: View {
    let pending: PanelState.Pending
    let state: PanelState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch pending.kind {
            case .quit(let info): quit(info).task(id: pending.id) { await state.countSessions() }
            case .force(let info): force(info)
            case .reset(let what): reset(what)
            }
        }
        .font(.callout)
        .padding(14)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        .padding(28)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private func heading(_ text: String, _ icon: PanelIcon?) -> some View {
        HStack(spacing: 9) {
            if let icon { PanelIconView(icon: icon, size: 32) }
            Text(text)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func buttons(_ confirm: String) -> some View {
        HStack {
            Spacer()
            Button("Vazgeç") { state.pending = nil }.hoverHighlight()
            Button(confirm, role: .destructive) { Task { await state.confirm() } }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .hoverHighlight()
                .disabled(state.isChecking)
        }
        .padding(.top, 4)
    }

    /// What a close may cut short, the same for a normal and a forced one.
    @ViewBuilder private func risks(_ info: TargetInfo) -> some View {
        if !pending.news.isEmpty {
            RiskNote(text: "Onay beklerken durum değişti. " + pending.news.joined(separator: " ")
                + " Kapatırsanız iş yarıda kalabilir.")
        } else if info.activity == .running {
            RiskNote(text: "Şu an bir iş sürüyor. Kapatırsanız yarıda kalabilir.")
        } else if let reason = info.activeReason {
            RiskNote(text: "Etkin görev kesintiye uğrayabilir. " + reason)
        } else if info.activity == .unclear {
            RiskNote(text: "Bir iş yapıp yapmadığı belirlenemedi.")
        } else if pending.risk.inFront {
            RiskNote(text: "Şu an ön planda.")
        }
    }

    @ViewBuilder private func quit(_ info: TargetInfo) -> some View {
        heading("“\(info.title)” kapatılsın mı?", info.icon)
        risks(info)
        Text(info.identity.effect).fixedSize(horizontal: false, vertical: true)
        if let dependency = info.dependency {
            Text(dependency).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if info.quit?.isClaudeApp == true {
            RiskNote(text: SessionSnapshot.quitWarning(activeSessions: pending.risk.activeSessions)
                .joined(separator: " "))
        }
        if info.identity.confidence == .unknown { ConfidenceLabel(confidence: .unknown) }
        let usage = info.isMainProcessOnly
            ? "Oturumun ana süreci şu an \(PanelFormat.memory(info.held)) kullanıyor; başlattıkları açık kalabilir"
            : "Şu an \(PanelFormat.memory(info.held)) kullanıyor"
        Text(usage + (info.quit.map { " · PID \($0.identity.pid)" } ?? "") + ".")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        buttons(info.activity == .running || !pending.news.isEmpty ? "Yine de kapat" : "Kapat")
    }

    @ViewBuilder private func force(_ info: TargetInfo) -> some View {
        if let target = info.quit {
            heading("“\(target.name)” zorla kapatılsın mı?", info.icon)
            risks(info)
            Text("Kaydetmedikleriniz kaybolabilir. Bu geri alınamaz.").fixedSize(horizontal: false, vertical: true)
            Text("PID \(String(target.identity.pid))").font(.caption).foregroundStyle(.secondary)
            buttons("Zorla kapat")
        }
    }

    @ViewBuilder private func reset(_ what: PreferenceStore.Reset) -> some View {
        let all = what == .all
        heading(all ? "Tüm tercihler sıfırlansın mı?" : "“Asla önerme” listesi sıfırlansın mı?", nil)
        Text(all ? "Verdiğiniz adlar, “asla önerme” listesi ve ertelemeler silinir. Bu geri alınamaz."
                 : "Daha önce önerilmemesini istedikleriniz yeniden önerilebilir. Bu geri alınamaz.")
            .fixedSize(horizontal: false, vertical: true)
        buttons("Sıfırla")
    }
}

struct PanelSettings: View {
    let state: PanelState
    @State private var confirmLogin = false

    var body: some View {
        VStack(spacing: 0) {
            PanelNavigationBar(title: "Ayarlar", state: state)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    caption("Yenileme sıklığı")
                    Picker("Yenileme sıklığı", selection: Binding(get: { state.interval },
                                                                  set: { state.actions.setInterval($0) })) {
                        ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) sn").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    caption("Korunan uygulamalar").padding(.top, 6)
                    card {
                        ForEach(state.protectedApps.keys.sorted(), id: \.self) { id in
                            HStack {
                                Text(state.protectedApps[id] ?? id)
                                Spacer()
                                Button("Kaldır") { state.actions.unprotect(id) }
                                    .controlSize(.small)
                                    .hoverHighlight()
                                    .accessibilityLabel("\(state.protectedApps[id] ?? id) için korumayı kaldır")
                            }
                        }
                        let available = state.openApps.filter { state.protectedApps[$0.id] == nil }
                        Menu("Açık uygulama ekle") {
                            ForEach(available, id: \.id) { app in
                                Button(app.name) { state.actions.protect(app) }
                            }
                        }
                        .fixedSize()
                        .hoverHighlight()
                        .disabled(available.isEmpty)
                    }

                    caption("Öneri tercihleri").padding(.top, 6)
                    if state.data?.preferences.readable == false {
                        RiskNote(text: "Tercihlerin okunamıyor. Yalnızca “Tümünü sıfırla” bunu düzeltir.")
                    }
                    card {
                        Button("Verdiğim adları sıfırla") { state.requestReset(.names) }.hoverHighlight()
                        Button("“Asla önerme” listesini sıfırla…") { state.requestReset(.neverSuggest) }.hoverHighlight()
                        Button("Ertelemeleri sıfırla") { state.requestReset(.snoozes) }.hoverHighlight()
                        Button("Tümünü sıfırla…") { state.requestReset(.all) }.hoverHighlight()
                    }
                    .controlSize(.small)

                    caption("Tam Disk Erişimi (isteğe bağlı)").padding(.top, 6)
                    card {
                        Text(state.fullDiskGranted ? "Açık." : "Kapalı. Memory bu olmadan da çalışır.")
                        Text("Açılırsa korunan klasörlerdeki proje adları da gösterilebilir.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Sistem Ayarları’nı aç") { state.actions.openFullDiskSettings() }.controlSize(.small).hoverHighlight()
                    }

                    caption("Başlangıç").padding(.top, 6)
                    card {
                        Toggle("Oturum açıldığında başlat", isOn: Binding {
                            state.loginStatus == .enabled || state.loginStatus == .requiresApproval
                        } set: { value in
                            confirmLogin = value
                            if !value { state.actions.setLaunchAtLogin(false) }
                        })
                        if confirmLogin {
                            Text("Memory’nin oturum açıldığında başlamasına izin veriyor musun?").font(.caption)
                            HStack {
                                Button("Vazgeç") { confirmLogin = false }.hoverHighlight()
                                Button("Etkinleştirmeyi onayla") {
                                    confirmLogin = false
                                    state.actions.setLaunchAtLogin(true)
                                }
                                .hoverHighlight()
                            }.controlSize(.small)
                        }
                        if state.loginStatus == .requiresApproval {
                            Text("macOS, giriş öğesi için Sistem Ayarları’nda onay bekliyor.").font(.caption)
                            Button("Giriş Öğeleri’ni aç") { state.actions.openLoginSettings() }.controlSize(.small).hoverHighlight()
                        }
                        if let error = state.loginError { Text(error).font(.caption).foregroundStyle(.red) }
                    }

                    HStack {
                        Button("Memory’den çık") { state.actions.quitMemory() }.hoverHighlight()
                        Spacer()
                        let bundle = Bundle.main.infoDictionary
                        if let version = PanelFormat.version(bundle) {
                            caption(version)
                                .accessibilityLabel(PanelFormat.version(bundle, spoken: true) ?? version)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(12)
            }
        }
        .font(.callout)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}
