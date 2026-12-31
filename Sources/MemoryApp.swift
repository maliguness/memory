import AppKit
import SwiftUI

/// The menu bar item and the translucent panel under it, as approved with Concept 3.2. The main path
/// is macOS 27's `expandedInterfaceDelegate` session, where the system keeps the selected look; the
/// classic target and action is the fallback when no session is started.
@main
@MainActor
final class MemoryApp: NSObject, NSApplicationDelegate, NSWindowDelegate, @MainActor NSStatusItemExpandedInterfaceDelegate {
    private let monitor = Monitor()
    private var statusItem: NSStatusItem?
    private var panel: MenuPanel?
    private var monitors: [Any] = []
    private var status = MenuStatus(nil)
    private var generation = 0
    private var usesSession = false
    private var drawsSelection = false
    private var isOpen = false
    /// Set while Memory itself ends the system session, as opposed to the system ending it.
    private var isClosing = false
    /// The system ended the session because of a close sent from the panel; the panel stayed open.
    private var outlivedSession = false
    /// Uptime of the opening, and of the press on the item that closed the panel.
    private var openedAt: TimeInterval = 0
    private var closingPress: TimeInterval?

    /// Borderless, yet able to take keys for search, naming and Escape.
    private final class MenuPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private static let cornerRadius: CGFloat = 16

    static func main() {
        let app = NSApplication.shared
        let delegate = MemoryApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.identifier = NSUserInterfaceItemIdentifier("memory-status")
        item.expandedInterfaceDelegate = self
        item.button?.target = self
        item.button?.action = #selector(buttonPressed)
        updateStatus()

        monitor.statusChanged = { [weak self] status in
            self?.status = status
            self?.updateStatus()
        }
        monitor.panel.heightChanged = { [weak self] in
            guard let self, let panel, isOpen else { return }
            positionPanel()
            panel.invalidateShadow()
        }
        monitor.quitClosed = { [weak self] in self?.takeKeys() }
        monitor.start()
        #if MEMORY_UI_TEST
        Task { await runPanelSmokeTest() }
        #endif
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opening the running menu bar app again provides a keyboard-accessible way to inspect it.
        if !isOpen { show() }
        return false
    }

    // MARK: Menu bar item

    /// Symbol and percentage as one template image, so that the menu bar picks the colour. Only the
    /// fallback path draws the selected capsule: `highlight(_:)` shows nothing on macOS 27.
    private func updateStatus() {
        statusItem?.button?.image = Self.statusImage(status, selected: drawsSelection)
        statusItem?.button?.setAccessibilityLabel(status.accessibilityLabel)
        statusItem?.button?.toolTip = status.toolTip
    }

    private func setSelected(_ selected: Bool) {
        drawsSelection = selected
        updateStatus()
    }

    private nonisolated static func statusImage(_ status: MenuStatus, selected: Bool) -> NSImage {
        let text = NSAttributedString(string: status.label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.black,
        ])
        func symbolImage(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        }
        // Every symbol sits in the space of the usual one, so that the item keeps its width.
        let slot = symbolImage("memorychip")?.size ?? NSSize(width: 18, height: 14)
        let symbol = symbolImage(status.symbol)
        let natural = symbol?.size ?? slot
        let scale = min(1, slot.width / natural.width, slot.height / natural.height)
        let symbolSize = NSSize(width: natural.width * scale, height: natural.height * scale)
        let size = NSSize(width: slot.width + text.size().width + 12, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            if selected {
                NSColor.black.withAlphaComponent(0.25).setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            }
            symbol?.draw(in: NSRect(x: 4.5 + (slot.width - symbolSize.width) / 2,
                                    y: (rect.height - symbolSize.height) / 2,
                                    width: symbolSize.width, height: symbolSize.height))
            text.draw(at: NSPoint(x: 4.5 + slot.width + 3, y: (rect.height - text.size().height) / 2))
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Opening and closing

    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        usesSession = true
        if isOpen, outlivedSession {
            // The item was clicked under a panel that is still open: that click closes it.
            Task { close() }
            return
        }
        if reopensWithClosingPress {
            Task { statusItem.expandedInterfaceSession?.cancel() }
            return
        }
        setSelected(false)
        show()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        if isOpen, !isClosing, monitor.holdsPanel, !pointerIsOnStatusItem {
            outlivedSession = true
            setSelected(true)
            return
        }
        if outlivedSession { setSelected(false) }
        hide(animated: animated)
    }

    @objc private func buttonPressed() {
        // A short wait, so that a system session can take the same click.
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !usesSession, statusItem?.expandedInterfaceSession == nil, !reopensWithClosingPress else { return }
            if isOpen {
                close()
            } else {
                show()
                setSelected(true)
            }
        }
    }

    private func close() {
        if let session = statusItem?.expandedInterfaceSession {
            isClosing = true
            session.cancel()
        } else if isOpen {
            setSelected(false)
            hide(animated: true)
        }
    }

    private func makePanel() -> MenuPanel {
        let frame = CGRect(origin: .zero, size: PanelState.size)
        let window = MenuPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.title = "Memory"
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.delegate = self

        // The frosted material of menus; the system makes it opaque with "reduce transparency".
        let effect = NSVisualEffectView(frame: frame)
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = Self.mask(radius: Self.cornerRadius)
        let host = NSHostingView(rootView: MemoryPanel(state: monitor.panel))
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.cornerRadius = Self.cornerRadius
        host.layer?.masksToBounds = true
        host.frame = effect.bounds
        host.autoresizingMask = [.width, .height]
        effect.addSubview(host)
        window.contentView = effect
        return window
    }

    private nonisolated static func mask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    private func show() {
        generation += 1
        let window = panel ?? makePanel()
        panel = window
        if !isOpen { openedAt = ProcessInfo.processInfo.systemUptime }
        isOpen = true
        closingPress = nil
        isClosing = false
        outlivedSession = false
        monitor.preparePanel()
        monitor.setPanelVisible(true)
        positionPanel()
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)
        window.invalidateShadow()
        installMonitors()
    }

    private func hide(animated: Bool) {
        guard isOpen, let panel else { return }
        isOpen = false
        isClosing = false
        outlivedSession = false
        removeMonitors()
        monitor.panel.pending = nil
        let closing = generation
        // Like a menu: opens at once, closes with a short fade.
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.orderOut(nil)
            monitor.setPanelVisible(false)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == closing else { return }
                self.panel?.orderOut(nil)
                // The process detail is let go only once the panel is out of sight.
                self.monitor.setPanelVisible(false)
            }
        }
    }

    /// Under the item, its left edge with the item's, pushed inwards where it would leave the screen.
    private func positionPanel() {
        guard let panel, let button = statusItem?.button, let host = button.window,
              let screen = host.screen ?? NSScreen.main else { return }
        let anchor = host.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let margin: CGFloat = 8
        let width = PanelState.size.width
        let x = max(visible.minX + margin, min(anchor.minX - 4, visible.maxX - width - margin))
        let top = min(anchor.minY, visible.maxY) - 4
        let height = min(monitor.panel.panelHeight, top - visible.minY - margin)
        panel.setFrame(CGRect(x: x, y: top - height, width: width, height: height), display: true)
    }

    // MARK: Dismissal and keys

    /// The press that closed the panel must not open it again.
    private var reopensWithClosingPress: Bool {
        closingPress.map { ProcessInfo.processInfo.systemUptime - $0 < 0.4 } == true
    }

    /// Any press outside closes the panel, and so does one on the item, which the system leaves to us.
    /// The time is the event's own: CGEventSource still reports the press before this one here.
    private func pressed(at time: TimeInterval, onItem: Bool) {
        guard isOpen else { return }
        if onItem {
            // The press that opened the panel may arrive only now.
            guard time > openedAt else { return }
            closingPress = time
        }
        close()
    }

    private var pointerIsOnStatusItem: Bool {
        guard let button = statusItem?.button, let window = button.window else { return false }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
    }

    func windowDidResignKey(_ notification: Notification) {
        // A press on the item is handled where it arrives.
        guard !pointerIsOnStatusItem else { return }
        guard monitor.holdsPanel else { close(); return }
        // While the close is under way, the application may need the keys for its own save question.
        guard isOpen, !monitor.isQuitting else { return }
        Task { takeKeys() }
    }

    /// Escape and search keep working in a panel that stayed open.
    private func takeKeys() {
        guard isOpen, let panel, !panel.isKeyWindow else { return }
        panel.makeKey()
    }

    private func installMonitors() {
        removeMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            let time = event.timestamp
            MainActor.assumeIsolated {
                if let self { self.pressed(at: time, onItem: self.pointerIsOnStatusItem) }
            }
        }) {
            monitors.append(global)
        }
        // The item's own window, should the click arrive in this process.
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            let time = event.timestamp
            MainActor.assumeIsolated {
                if let self, self.pointerIsOnStatusItem { self.pressed(at: time, onItem: true) }
            }
            return event
        }) {
            monitors.append(local)
        }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }) {
            monitors.append(keys)
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    private func handle(_ event: NSEvent) -> Bool {
        let state = monitor.panel
        if event.keyCode == 53 {  // Escape
            if !state.handleEscape() { close() }
            return true
        }
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers else { return false }
        switch key {
        case "q": NSApp.terminate(nil)
        case "w": close()
        case ",":
            state.pending = nil
            state.detail = nil
            state.showsSettings = true
        case "f": state.toggleSearch()
        default: return false
        }
        return true
    }

    #if MEMORY_UI_TEST
    private func runPanelSmokeTest() async {
        func waitFor(_ ready: () -> Bool) async -> Bool {
            for _ in 0..<80 {
                if ready() { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }

        guard await waitFor({ monitor.memory?.percent != nil }),
              status.percent != nil, status.percent == monitor.memory?.percent,
              statusItem?.button?.accessibilityLabel() == status.accessibilityLabel,
              statusItem?.button?.accessibilityLabel()?.hasSuffix("%") == true,
              panel == nil, monitor.applications == nil, NSApp.activationPolicy() == .accessory else {
            fputs("FAIL menu status title or accessory activation policy\n", stderr)
            exit(1)
        }
        print("PASS menu status percentage and accessory activation policy")

        show()
        guard await waitFor({ monitor.panel.data?.groups.isEmpty == false }),
              panel?.isVisible == true, panel?.frame.width == PanelState.size.width else {
            fputs("FAIL panel: visible=\(String(describing: panel?.isVisible)) size=\(String(describing: panel?.frame.size)) apps=\(String(describing: monitor.applications?.rows.count))\n", stderr)
            exit(1)
        }
        print("PASS native panel opens with live application data")
        if let sample = monitor.applications {
            let matching = sample.allProcesses.filter { $0.matches("MATLAB") }
            let listed = monitor.panel.data?.groups.flatMap(\.allProcesses).map(\.id) ?? []
            print("PANEL_LIVE total=\(sample.allProcesses.count) listed=\(listed.count) matlab=\(matching.map { $0.id.pid })")
            guard listed.count == Set(listed).count, listed.count == sample.allProcesses.count else {
                fputs("FAIL every process listed exactly once\n", stderr)
                exit(1)
            }
        }
        var maxFootprint: UInt64 = 0
        for _ in 0..<5 {
            try? await Task.sleep(for: .seconds(1))
            if let footprint = ProcessRecord.counters(getpid())?.footprint {
                maxFootprint = max(maxFootprint, footprint)
            }
        }
        print("PANEL_PEAK_BYTES \(maxFootprint)")

        close()
        guard await waitFor({ monitor.applications == nil && monitor.panel.data == nil }) else {
            fputs("FAIL hidden panel retained process detail\n", stderr)
            exit(1)
        }
        print("PASS closing the panel releases process detail")

        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        show()
        guard await waitFor({ panel?.isVisible == true && monitor.panel.data?.groups.isEmpty == false }) else {
            fputs("FAIL process sampling after simulated wake\n", stderr)
            exit(1)
        }
        print("PASS process sampling resumes after simulated sleep/wake notifications")
        close()
        guard await waitFor({ panel?.isVisible == false }) else {
            fputs("FAIL panel did not close before the quit test\n", stderr)
            exit(1)
        }

        // Closing the application in front from the panel leaves the panel open.
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.addsToRecentItems = false
        guard let path = CommandLine.arguments.dropFirst().first,
              let app = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) else {
            fputs("FAIL quit fixture did not launch\n", stderr)
            exit(1)
        }
        func fail(_ message: String) -> Never {
            if !app.isTerminated { app.forceTerminate() }
            fputs("FAIL \(message)\n", stderr)
            exit(1)
        }
        _ = await waitFor({ app.isActive })
        print("QUIT_FIXTURE active=\(app.isActive)")
        show()
        func fixture() -> TargetInfo? {
            guard let data = monitor.panel.data,
                  let group = data.groups.first(where: { $0.allProcesses.contains { $0.id.pid == app.processIdentifier } })
            else { return nil }
            return data.info(for: group)
        }
        guard await waitFor({ fixture()?.quit != nil }), let info = fixture() else { fail("quit fixture is not listed") }
        monitor.panel.requestQuit(info)
        for _ in 0..<3 where monitor.panel.pending != nil { await monitor.panel.confirm() }
        guard monitor.isQuitting || app.isTerminated else { fail("quit fixture was not asked to close") }
        // What the system does to the menu bar session when the focus moves.
        if let statusItem { statusItemDidEndExpandedInterfaceSession(statusItem, animated: true) }
        guard await waitFor({ app.isTerminated && !monitor.isQuitting }) else { fail("quit fixture kept running") }
        try? await Task.sleep(for: .seconds(3))
        guard isOpen, panel?.isVisible == true, panel?.alphaValue == 1 else {
            fail("panel closed together with the application it closed")
        }
        print("PASS panel stays open after closing an application from it (key=\(panel?.isKeyWindow == true))")
        close()
        guard await waitFor({ panel?.isVisible == false }) else { fail("panel no longer closes after a quit") }
        print("PASS the panel still closes on request after a quit")

        // A second press on the item closes the panel, and letting go does not open it again.
        let uptime = { ProcessInfo.processInfo.systemUptime }
        usesSession = false
        let opening = uptime()
        try? await Task.sleep(for: .milliseconds(20))
        show()
        pressed(at: opening, onItem: true)
        guard isOpen else { fail("the opening press closed the panel") }
        try? await Task.sleep(for: .milliseconds(200))
        pressed(at: uptime(), onItem: true)
        guard !isOpen else { fail("a second press on the item left the panel open") }
        buttonPressed()
        try? await Task.sleep(for: .milliseconds(600))
        guard !isOpen, panel?.isVisible == false else { fail("the closing press opened the panel again") }
        buttonPressed()
        guard await waitFor({ isOpen }) else { fail("a third press did not open the panel") }
        close()
        print("PASS pressing the item opens and closes the panel in turn")
        exit(0)
    }
    #endif
}
