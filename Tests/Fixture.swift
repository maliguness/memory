import AppKit

@main
@MainActor
final class Fixture: NSObject, NSApplicationDelegate {
    private let refusesQuit = CommandLine.arguments.contains("--refuse-quit")
    private var child: Process?

    static func main() {
        let app = NSApplication.shared
        let delegate = Fixture()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !refusesQuit else { return }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["90"]
        if (try? child.run()) != nil { self.child = child }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        refusesQuit ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let child, child.isRunning { child.terminate() }
    }
}
