import AppKit
import Foundation

/// An app whose window takes the keyboard only from the key click Debut posts to it, while naming
/// that window as its focused one throughout, the way Dia does: fronting Dia without the click
/// left its raised window in front with no keyboard, and Dia's AX focused window still named it
/// (KHA-1472). Each deactivation takes the click away again, so every switch in needs its own.
///
/// The window keys itself on the click rather than leaving that to AppKit: Debut's click lands
/// far outside the window's frame, and AppKit's own mouse-down handling ignored it here.
///
/// The fixture appends what it saw to `journal`: `key` and `resign` as its window gains and loses
/// key status, and `typed:<characters>` for each key that reached the window.
enum ClickToKeyFixture {
    static let subcommand = "click-to-key-fixture"
    static let bundleIdentifier = "com.thomplth.debut.e2e.click-to-key"
    static let title = "Click to key"
    static let journal = URL(fileURLWithPath: "/tmp/debut-e2e-fixtures/click-to-key.journal")

    static func run() -> Never {
        let application = ClickToKeyApplication.shared as! ClickToKeyApplication
        application.setActivationPolicy(.regular)
        let window = ClickToKeyWindow(
            contentRect: NSRect(x: 240, y: 200, width: 640, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        let recorder = TypedKeyRecorder(frame: window.contentLayoutRect)
        window.contentView = recorder
        window.initialFirstResponder = recorder
        application.window = window
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { window.clicked = false }
        }
        window.orderFront(nil)
        application.run()
        exit(0)
    }

    static func record(_ line: String) {
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: journal) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: journal)
        }
    }

    static func journalLines() -> [String] {
        ((try? String(contentsOf: journal, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    static func resetJournal() {
        try? FileManager.default.createDirectory(
            at: journal.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? Data().write(to: journal)
    }

    static func makeBundle() -> URL? {
        FixtureBundle.make(named: "ClickToKey", bundleIdentifier: bundleIdentifier)
    }
}

final class ClickToKeyApplication: NSApplication {
    var window: ClickToKeyWindow?

    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
        if event.type == .leftMouseDown, let window, event.windowNumber == window.windowNumber {
            window.clicked = true
            window.makeKey()
        }
    }

    override func accessibilityFocusedWindow() -> Any? {
        window
    }
}

final class ClickToKeyWindow: NSWindow {
    var clicked = false

    override var canBecomeKey: Bool { clicked }

    override func becomeKey() {
        super.becomeKey()
        ClickToKeyFixture.record("key")
    }

    override func resignKey() {
        super.resignKey()
        ClickToKeyFixture.record("resign")
    }
}

final class TypedKeyRecorder: NSView {
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        ClickToKeyFixture.record("typed:\(event.charactersIgnoringModifiers ?? "")")
    }
}
