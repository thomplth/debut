import AppKit
import Foundation

/// An app that opens its window and then answers nothing for several seconds, the way a heavy app
/// does while it starts. Debut registers with every launching app, and each registration waits for
/// that app's main thread.
enum HungLaunchFixture {
    static let subcommand = "hung-launch-fixture"
    static let bundleIdentifier = "com.thomplth.debut.e2e.hung-launch"
    static let title = "Hung launch"
    /// Long enough to cover every delay in Debut's registration retries.
    static let hang: TimeInterval = 6

    static func run() -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 640, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { Thread.sleep(forTimeInterval: hang) }
        application.run()
        exit(0)
    }

    static func makeBundle() -> URL? {
        FixtureBundle.make(named: "HungLaunch", bundleIdentifier: bundleIdentifier)
    }
}
