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
    private var generation = 0
    private var usesSession = false
    private var drawsSelection = false
    private var isOpen = false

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

        monitor.statusChanged = { [weak self] in self?.updateStatus() }
        monitor.panel.heightChanged = { [weak self] in
            guard let self, let panel, isOpen else { return }
            positionPanel()
            panel.invalidateShadow()
        }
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
        let label = monitor.memory?.percent.map { "\($0)%" } ?? "—"
        statusItem?.button?.image = Self.statusImage(label: label, selected: drawsSelection)
        statusItem?.button?.setAccessibilityLabel("Memory, bellek kullanımı \(label)")
        statusItem?.button?.toolTip = "Memory · Bellek kullanımı \(label)"
    }

    private func setSelected(_ selected: Bool) {
        drawsSelection = selected
        updateStatus()
    }

    private nonisolated static func statusImage(label: String, selected: Bool) -> NSImage {
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.black,
        ])
        let symbol = NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        let symbolSize = symbol?.size ?? NSSize(width: 18, height: 14)
        let size = NSSize(width: symbolSize.width + text.size().width + 12, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            if selected {
                NSColor.black.withAlphaComponent(0.25).setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            }
            symbol?.draw(in: NSRect(x: 4.5, y: (rect.height - symbolSize.height) / 2,
                                    width: symbolSize.width, height: symbolSize.height))
            text.draw(at: NSPoint(x: 4.5 + symbolSize.width + 3, y: (rect.height - text.size().height) / 2))
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Opening and closing

    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        usesSession = true
        setSelected(false)
        show()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        hide(animated: animated)
    }

    @objc private func buttonPressed() {
        // A short wait, so that a system session can take the same click.
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !usesSession, statusItem?.expandedInterfaceSession == nil else { return }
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
        isOpen = true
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

    private var pointerIsOnStatusItem: Bool {
        guard let button = statusItem?.button, let window = button.window else { return false }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
    }

    func windowDidResignKey(_ notification: Notification) {
        // A click on the item itself is the system's to handle.
        if !pointerIsOnStatusItem { close() }
    }

    private func installMonitors() {
        removeMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, !self.pointerIsOnStatusItem { self.close() }
            }
        }) {
            monitors.append(global)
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
        exit(0)
    }
    #endif
}
