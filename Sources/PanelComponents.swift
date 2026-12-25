import AppKit
import SwiftUI

/// The card of Concept 3.2: a 10 pt corner and a system fill; no second glass over the material.
/// A card made of several pieces rounds only its first and last one.
struct HybridSurface: ViewModifier {
    var top = true
    var bottom = true
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background { edges(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .quaternarySystemFill))) }
            .overlay {
                if contrast == .increased {
                    edges(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.6)))
                }
            }
    }

    /// An open side is drawn past the piece and cut off there, so that it joins the next one.
    private func edges(_ shape: some View) -> some View {
        shape
            .padding(.top, top ? 0 : -20)
            .padding(.bottom, bottom ? 0 : -20)
            .clipped()
            // Clipping hides the overhang but would still let it take the next piece's clicks.
            .allowsHitTesting(false)
    }
}

extension View {
    func hybridSurface(top: Bool = true, bottom: Bool = true) -> some View {
        modifier(HybridSurface(top: top, bottom: bottom))
    }
}

extension Suitability {
    var color: Color {
        switch self {
        case .safe: .green
        case .review: .orange
        case .keep, .protected: .secondary
        }
    }
}

extension PanelIcon.Tint {
    var color: Color {
        switch self {
        case .gray: .gray
        case .orange: .orange
        case .green: .green
        case .brown: .brown
        case .blue: .blue
        case .red: .red
        case .indigo: .indigo
        }
    }
}

/// Installed icons, kept only while the panel is open.
@MainActor
enum PanelIcons {
    private static var cache: [String: NSImage] = [:]

    static func image(_ path: String) -> NSImage {
        if let cached = cache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache[path] = image
        return image
    }

    static func clear() { cache = [:] }
}

struct PanelIconView: View {
    let icon: PanelIcon
    var size: CGFloat = 28

    var body: some View {
        switch icon {
        case .app(let path):
            Image(nsImage: PanelIcons.image(path))
                .resizable()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        case .symbol(let name, let tint):
            RoundedRectangle(cornerRadius: size * 0.86 * 0.24, style: .continuous)
                .fill(tint.color.opacity(0.18))
                .frame(width: size * 0.86, height: size * 0.86)
                .overlay {
                    Image(systemName: name)
                        .font(.system(size: size * 0.43, weight: .medium))
                        .foregroundStyle(tint.color)
                }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Pointer highlight

extension EnvironmentValues {
    /// Changes when the panel closes. A window that is ordered out does not say that the pointer left.
    @Entry var hoverEpoch = 0
}

/// The translucent fill of what the pointer is over, in the system's own label colour.
struct HoverFill: View {
    var radius: CGFloat = 6
    var isPressed = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let strength = isPressed ? 0.16 : 0.09
        RoundedRectangle(cornerRadius: radius)
            .fill(Color.primary.opacity(contrast == .increased ? strength * 1.7 : strength))
            .allowsHitTesting(false)
    }
}

/// Marks what the pointer is over. Drawn over the control, `outset` past it, so that it moves nothing.
/// Apply before `.disabled`: a disabled control is not marked.
struct HoverHighlight: ViewModifier {
    var radius: CGFloat = 6
    var outset = CGSize.zero
    var isPressed = false
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.hoverEpoch) private var epoch

    func body(content: Content) -> some View {
        content
            .overlay {
                if isEnabled, isHovering || isPressed {
                    HoverFill(radius: radius, isPressed: isPressed)
                        .padding(.horizontal, -outset.width)
                        .padding(.vertical, -outset.height)
                }
            }
            .onHover { isHovering = $0 }
            .onChange(of: epoch) { isHovering = false }
    }
}

/// The plain style with the highlight: the same look at rest and when disabled, darker while pressed.
struct HoverButtonStyle: ButtonStyle {
    var radius: CGFloat = 6
    var outset = CGSize.zero

    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration, radius: radius, outset: outset)
    }

    private struct Label: View {
        let configuration: Configuration
        let radius: CGFloat
        let outset: CGSize
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : 0.5)
                .modifier(HoverHighlight(radius: radius, outset: outset, isPressed: configuration.isPressed))
        }
    }
}

extension ButtonStyle where Self == HoverButtonStyle {
    static var hover: HoverButtonStyle { HoverButtonStyle() }
    static func hover(radius: CGFloat = 6, x: CGFloat = 0, y: CGFloat = 0) -> HoverButtonStyle {
        HoverButtonStyle(radius: radius, outset: CGSize(width: x, height: y))
    }
}

extension View {
    /// For controls that keep a system style.
    func hoverHighlight(radius: CGFloat = 6) -> some View {
        modifier(HoverHighlight(radius: radius))
    }
}

/// A segmented control marks nothing by itself: this marks the unchosen one of two equal segments.
struct SegmentHover: ViewModifier {
    let selected: Int
    @State private var hovered: Int?
    @State private var width: CGFloat = 0
    @Environment(\.hoverEpoch) private var epoch

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay {
                if let hovered, hovered != selected {
                    HStack(spacing: 0) {
                        ForEach(0..<2, id: \.self) { index in
                            if index == hovered { HoverFill() } else { Color.clear }
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                let segment: Int? = if case .active(let point) = phase { point.x < width / 2 ? 0 : 1 } else { nil }
                if segment != hovered { hovered = segment }
            }
            .onChange(of: epoch) { hovered = nil }
    }
}

extension View {
    func segmentHover(selected: Int) -> some View {
        modifier(SegmentHover(selected: selected))
    }
}

struct HeaderButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover)
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct SearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Uygulama ara", text: $text)
                .textFieldStyle(.plain)
                .help("Uygulama adı veya PID yazabilirsiniz")
                .accessibilityLabel("Uygulama adı veya PID ile ara")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.hover(x: 3, y: 3))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Aramayı temizle")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
    }
}

/// Symbol and word together; the colour only supports them.
struct ActivityBadge: View {
    let activity: PanelActivity

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: activity.symbol)
                .foregroundStyle(activity == .running ? Color.green : .secondary)
            Text(activity.title).foregroundStyle(.secondary)
        }
        .font(.caption)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activity.title)
    }
}

struct ProjectTag: View {
    let name: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "folder.fill").font(.system(size: 8)).foregroundStyle(.secondary)
            Text(name).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(.quaternary, in: .rect(cornerRadius: 4))
        .help("Proje: \(name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Proje \(name)")
    }
}

struct RiskNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(text).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.orange.opacity(0.14), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

struct TierHeader: View {
    let tier: Suitability

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: tier.symbol).foregroundStyle(tier.color).accessibilityHidden(true)
            Text(tier.title).font(.subheadline.weight(.semibold))
            Text("· " + tier.hint).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct SuitabilityLabel: View {
    let suitability: Suitability

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: suitability.symbol).foregroundStyle(suitability.color)
            Text("Kapatma: \(suitability.title)").foregroundStyle(.secondary)
        }
        .font(.caption)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Kapatmaya uygunluk: \(suitability.title)")
    }
}

/// How sure the identification is; deliberately without colour.
struct ConfidenceLabel: View {
    let confidence: Confidence

    var body: some View {
        Label("Tanıma: \(confidence.title)", systemImage: confidence.symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel("Tanıma güveni: \(confidence.title)")
    }
}

/// The close button as a symbol. It only ever opens a confirmation.
struct QuitIconButton: View {
    let info: TargetInfo
    let state: PanelState

    var body: some View {
        if info.quit == nil {
            Image(systemName: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 22)
                .help("Korunuyor. " + info.reason)
                .accessibilityLabel("\(info.title) korunuyor, kapatılamaz")
        } else {
            Button { state.requestQuit(info) } label: {
                Image(systemName: "xmark.circle")
                    .font(.system(size: 14))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover)
            .foregroundStyle(.tertiary)
            .disabled(state.isQuitting)
            .help("Kapat…")
            .accessibilityLabel("\(info.title): kapat")
        }
    }
}

/// Keeps its place when there is nothing to open.
struct DisclosureChevron: View {
    let isExpanded: Bool?
    let name: String
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let isExpanded {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { toggle() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 14, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.hover(radius: 4, x: 3))
            .foregroundStyle(.secondary)
            .accessibilityLabel("\(name): \(isExpanded ? "parçaları gizle" : "parçaları göster")")
        } else {
            Color.clear.frame(width: 14, height: 1).accessibilityHidden(true)
        }
    }
}

/// Drawn rather than a system progress bar, which loses its colour in a window that is not key.
struct MemoryBar: View {
    let fraction: Double
    var color = Color.secondary
    var height: CGFloat = 6

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule()
                        .fill(color)
                        .frame(width: max(height, geometry.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: height)
            .accessibilityHidden(true)
    }
}

struct NoticeBar: View {
    let state: PanelState

    var body: some View {
        if let notice = state.notice {
            HStack(spacing: 8) {
                if state.isQuitting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: notice.failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(notice.failed ? .orange : .green)
                        .accessibilityHidden(true)
                }
                // A refusal is read in full.
                Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let target = notice.forceTarget {
                    Button("Zorla kapat…") { state.requestForce(target) }.controlSize(.small).hoverHighlight()
                }
                if !state.isQuitting {
                    Button { state.actions.clearNotice() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.hover(x: 4, y: 4))
                        .accessibilityLabel("Bildirimi gizle")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.5))
        }
    }
}

// MARK: - Thermal state

/// One quiet line while all is well; colour and advice only once macOS starts holding the Mac back.
struct ThermalRow: View {
    let state: ProcessInfo.ThermalState
    var temperature: Double?

    private var level: (title: String, color: Color, advice: String?) {
        switch state {
        case .nominal: ("Normal", .green, nil)
        case .fair: ("Ilık", .yellow, nil)
        case .serious: ("Yüksek", .orange, "Mac ısındı; yavaşlayabilir. Ağır işleri azaltın.")
        case .critical: ("Kritik", .red, "Mac çok ısındı. Ağır işleri durdurun.")
        @unknown default: ("Bilinmiyor", .secondary, nil)
        }
    }

    var body: some View {
        let level = level
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "thermometer.medium")
                .foregroundStyle(level.color)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text("Isıl durum: \(level.title)" + (temperature.map { " · Çip \(Int($0.rounded())) °C" } ?? ""))
                    .monospacedDigit()
                    .font(level.advice == nil ? .caption : .callout.weight(.semibold))
                if let advice = level.advice {
                    Text(advice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Memory status

/// Pressure (macOS's own level) and occupancy (how much of the RAM is used) are two separate things.
struct StatusCard: View {
    let memory: SystemMemory?
    let history: MemoryHistory
    var chipTemperature: Double?
    /// macOS's own thermal level, not a temperature. Read once, then only when macOS reports a change.
    @State private var thermal = ProcessInfo.processInfo.thermalState

    private var pressureColor: Color {
        switch memory?.pressure {
        case .normal: .green
        case .warning: .orange
        case .critical: .red
        case nil: .secondary
        }
    }
    private var symbol: String {
        switch memory?.pressure {
        case .normal: "checkmark.circle.fill"
        case .warning, .critical: "exclamationmark.circle.fill"
        case nil: "questionmark.circle"
        }
    }
    private var advice: String {
        switch memory?.pressure {
        case .normal: "Mac rahat. RAM’in dolu olması sorun değil."
        case .warning: "Mac yavaşlayabilir."
        case .critical: "Mac zorlanıyor. Bir şeyler kapatın."
        case nil: "macOS baskı düzeyini bildirmedi."
        }
    }

    private func gigabytes(_ bytes: UInt64?) -> String {
        bytes.map { PanelFormat.gigabytes(bytes: $0) } ?? "Ölçülemedi"
    }

    var body: some View {
        let total = memory.map { "\(($0.total + 536_870_912) / 1_073_741_824) GB" } ?? "—"
        let percent = memory?.percent
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 22))
                    .foregroundStyle(pressureColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Bellek baskısı: \(memory?.pressure?.title ?? "Ölçülemedi")").font(.headline)
                    Text(advice).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    ForEach([Pressure.normal, .warning, .critical], id: \.self) { level in
                        Capsule()
                            .fill(level == memory?.pressure ? AnyShapeStyle(pressureColor) : AnyShapeStyle(.quaternary))
                            .frame(width: 14, height: 5)
                    }
                }
                .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            ThermalRow(state: thermal, temperature: chipTemperature)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("RAM doluluğu").font(.caption).foregroundStyle(.secondary)
                    Text(percent.map { "%\($0)" } ?? "—")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Spacer()
                    Text("\(gigabytes(memory?.used)) / \(total)")
                        .font(.callout)
                        .monospacedDigit()
                }
                MemoryBar(fraction: Double(percent ?? 0) / 100, color: .blue, height: 5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(percent.map {
                "RAM doluluğu yüzde \($0). \(gigabytes(memory?.used)) kullanılıyor, toplam \(total)."
            } ?? "RAM doluluğu ölçülemedi")
            HStack(alignment: .bottom, spacing: 14) {
                stat("Sıkıştırılmış", gigabytes(memory?.compressed))
                stat("Takas (swap)", gigabytes(memory?.swap))
                Spacer(minLength: 0)
                trend(total)
            }
        }
        .padding(8)
        .hybridSurface()
        .onAppear { thermal = ProcessInfo.processInfo.thermalState }
        // Posted on any queue.
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in thermal = ProcessInfo.processInfo.thermalState }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func trend(_ total: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            TrendLine(history: history, total: memory?.total ?? 0)
                .frame(width: 140, height: 18)
            Text("Son 30 dk · 0–\(total)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("RAM doluluğu, son 30 dakika")
        .accessibilityValue(history.points.count < 2 ? "henüz veri yok"
            : "\(gigabytes(history.points.first?.used)) değerinden \(gigabytes(history.points.last?.used)) değerine")
    }
}

/// x is the last 30 minutes, y is 0 to all of the RAM, so that a rise is not overstated. A `Path`
/// rather than Swift Charts, which took about 40 MB of passing graphics memory per redraw.
private struct TrendLine: View {
    let history: MemoryHistory
    let total: UInt64
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Path { path in
                for y in [0, size.height] {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            .stroke(scheme == .dark ? Color(nsColor: .separatorColor) : Color.black.opacity(0.13), lineWidth: 1)
            Path { path in
                guard total > 0, let newest = history.points.last?.date else { return }
                for segment in history.segments {
                    path.addLines(segment.map { point in
                        CGPoint(x: size.width * (1 - newest.timeIntervalSince(point.date) / MemoryHistory.span),
                                y: size.height * (1 - Double(point.used) / Double(total)))
                    })
                }
            }
            // Plain system blue: a system colour turns vibrant on the material.
            .stroke(scheme == .dark ? Color(red: 0, green: 145 / 255, blue: 1) : Color(red: 0, green: 136 / 255, blue: 1),
                    lineWidth: 1.5)
        }
    }
}
