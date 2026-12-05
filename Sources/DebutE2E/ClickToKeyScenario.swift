import AppKit
import Carbon.HIToolbox
import CoreGraphics
import DebutCore

/// KHA-1472: a window Debut switches to must take typed keys, including in an app whose AX focused
/// window names it before it is key. Debut once skipped its key click on that evidence, and Dia's
/// window came forward without the keyboard.
@MainActor
func scenario_click_to_key_switch() {
    header("A switched-to window takes typed keys in an app that keys its window only on a click (KHA-1472)")
    let commandTabCheck = "Command-Tab into an app that keys its window only on a click types into that window"
    let shortcutCheck = "An app shortcut revealing an app that keys its window only on a click types into that window"
    func skipAll(_ reason: String) {
        for check in [commandTabCheck, shortcutCheck] { skipTest(check, reason: reason) }
    }

    let fixtureDocuments = currentFixtureWindowIDs()
    guard let previous = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
        .first(where: { editor in
            fixtureDocuments.contains { windowOwnerPID($0) == editor.processIdentifier }
        })
    else {
        skipAll("No shared TextEdit fixture is running to switch from")
        return
    }
    guard let bundle = ClickToKeyFixture.makeBundle() else {
        skipAll("The click-to-key fixture bundle could not be written")
        return
    }

    let originalSettingsData = try? Data(contentsOf: settingsFile)
    defer {
        _ = terminateDebutAndWait()
        if let originalSettingsData {
            try? originalSettingsData.write(to: settingsFile, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: settingsFile)
        }
    }
    let shortcutKey = CGKeyCode(kVK_ANSI_J)
    let shortcutFlags: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
    var settings = (try? settingsStore.loadSettings()) ?? AppSettings()
    settings.applicationShortcuts = [ApplicationShortcut(
        bundleID: ClickToKeyFixture.bundleIdentifier,
        appName: "ClickToKey",
        appPath: bundle.path,
        combo: KeyCombo(keyCode: Int(shortcutKey), command: true, control: true, option: true)
    )]
    try? settingsStore.saveSettings(settings)

    ClickToKeyFixture.resetJournal()
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    configuration.createsNewApplicationInstance = true
    configuration.arguments = [ClickToKeyFixture.subcommand]
    let launched = LockedBox<NSRunningApplication>()
    let launchFailure = LockedBox<String>()
    let launchAnswered = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { application, error in
        launched.store(application)
        launchFailure.store(error.map { String(describing: $0) })
        launchAnswered.signal()
    }
    _ = launchAnswered.wait(timeout: .now() + 20)
    guard let fixture = launched.load() else {
        info("  Fixture launch failed: \(launchFailure.load() ?? "timed out")")
        skipAll("The click-to-key fixture did not launch")
        return
    }
    defer { fixture.forceTerminate() }
    let pid = fixture.processIdentifier

    func fixtureWindowID() -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowName as String] as? String) == ClickToKeyFixture.title
        }.flatMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }
    let opened = waitFor(timeout: 15) { fixtureWindowID() != nil }

    clearDiagnosticFile()
    let debutReady = waitForDebutReady(launchDebut())
    let tracked = opened && debutReady && waitFor(timeout: 12) {
        guard let windowID = fixtureWindowID() else { return false }
        return SpaceController.decodeWindowIDs(readState()["windowIDsBySpace"] ?? "")
            .contains { $0.contains(windowID) }
    }
    info("Click-to-key fixture: pid=\(pid) window=\(fixtureWindowID().map(String.init) ?? "none") "
        + "opened=\(opened) debutReady=\(debutReady) tracked=\(tracked)")
    guard tracked else {
        skipAll("Debut does not track the click-to-key fixture's window")
        return
    }

    func frontmostPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    /// Leaves `previous` frontmost with the fixture the app before it, so both the overlay's
    /// previous-app commit and the shortcut's reveal have the fixture to bring back.
    func returnToPrevious() -> Bool {
        let fixtureVisited = waitFor {
            _ = fixture.activate()
            return frontmostPID() == pid
        }
        let previousInFront = waitFor {
            _ = previous.activate()
            return frontmostPID() == previous.processIdentifier
        }
        return fixtureVisited && previousInFront
    }

    func switchIn(_ check: String, by input: () -> Void) {
        guard returnToPrevious() else {
            info("  frontmost=\(frontmostPID().map(String.init) ?? "none") previous=\(previous.processIdentifier)")
            skipTest(check, reason: "macOS did not hand activation between TextEdit and the fixture")
            return
        }
        let journalStart = ClickToKeyFixture.journalLines().count
        func journal() -> [String] { Array(ClickToKeyFixture.journalLines().dropFirst(journalStart)) }
        let eventsBefore = eventCursor()
        input()
        let fronted = waitFor { frontmostPID() == pid }
        let keyed = fronted && waitFor { journal().contains("key") }
        // Typed only into the fixture: a K landing in TextEdit would retitle its shared fixture
        // documents as edited, and later groups find those windows by title.
        if fronted {
            postKeyDown(keyCode: CGKeyCode(kVK_ANSI_K))
            postKeyUp(keyCode: CGKeyCode(kVK_ANSI_K))
        }
        let typed = fronted && waitFor { journal().contains("typed:k") }
        test(check) {
            if !typed {
                info("  fronted=\(fronted) keyed=\(keyed) journal=\(journal()) "
                    + "frontmost=\(frontmostPID().map(String.init) ?? "none") "
                    + "deliveries=\(events(since: eventsBefore) { ($0["event"] ?? "").hasPrefix("window_focus_delivery") || $0["event"] == "application_shortcut" })")
            }
            return typed
        }
    }

    switchIn(commandTabCheck) {
        postFlagsChanged(flags: [.maskCommand])
        wait(0.05)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        postFlagsChanged(flags: [])
    }
    switchIn(shortcutCheck) {
        postKeyDown(keyCode: shortcutKey, flags: shortcutFlags)
        postKeyUp(keyCode: shortcutKey, flags: shortcutFlags)
    }
}

private func windowOwnerPID(_ windowID: CGWindowID) -> pid_t? {
    let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]] ?? []
    return windows.first.flatMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value }
}
