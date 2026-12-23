import AppKit
import Carbon.HIToolbox
import CoreGraphics
import DebutCore

/// Raising a window ahead of its desktop's reveal, and closing one from the overlay, each asked
/// the window's app from Debut's main thread, so an app that had stopped answering froze the
/// switcher until macOS gave up on it. SIGSTOP is an app that answers nothing.
@MainActor
func scenario_stopped_app_window_actions() {
    header("Switching to and closing a window of a stopped app")
    let switchCheck = "Command-Tab reaches a stopped app's window on another desktop without waiting for it"
    let closeCheck = "Command-W on a stopped app's window leaves the overlay responsive"
    let stallCheck = "Debut's main thread never waits for the stopped app"

    func skipAll(_ reason: String) {
        for check in [switchCheck, closeCheck, stallCheck] { skipTest(check, reason: reason) }
    }

    /// Below the second Debut's own Accessibility timeout holds a blocked caller.
    let unansweredRequestMilliseconds = 900.0

    let spaces = SpaceService()
    let windows = AccessibilityWindowService()
    guard spaces.desktopCount() >= 2 else {
        skipAll("This host has one desktop, so no window is on a hidden one")
        return
    }
    guard !healthEvents().isEmpty else {
        skipAll("This build records no main run-loop stalls")
        return
    }
    defer { _ = quickSwitch(to: 0, using: spaces) }

    func modelSpace(of windowID: CGWindowID) -> Int? {
        SpaceController.decodeWindowIDs(readState()["windowIDsBySpace"] ?? "")
            .firstIndex { $0.contains(windowID) }
    }

    _ = quickSwitch(to: 1, using: spaces)
    let document = writeFixtureFile(named: "stopped-app.txt", contents: "Debut stopped app fixture\n")
    let pid = launchNewTextEditInstance(opening: [document])
    defer {
        if pid > 0 {
            kill(pid, SIGCONT)
            NSRunningApplication(processIdentifier: pid)?.forceTerminate()
        }
    }
    var fixture: WindowInfo?
    let ready = pid > 0 && waitFor(timeout: 15) {
        guard let window = windows.listWindows().first(where: { $0.ownerPID == pid }) else { return false }
        fixture = window
        return modelSpace(of: window.windowID) == 1 && liveKeyboardFocus()?.windowID == window.windowID
    }
    guard ready, let windowID = fixture?.windowID, quickSwitch(to: 0, using: spaces) else {
        info("  Stopped-app fixture: pid=\(pid) window=\(fixture.map { "\($0.windowID)" } ?? "none")")
        for check in [switchCheck, closeCheck, stallCheck] { test(check) { false } }
        return
    }

    let stallsBefore = healthEvents().count
    kill(pid, SIGSTOP)

    func tab(_ flags: CGEventFlags) {
        postFlagsChanged(flags: flags)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: flags)
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: flags)
    }

    func openOverlay(selecting space: Int) -> Bool {
        tab(.maskCommand)
        guard waitFor(timeout: 8, { readState()["overlayVisible"] == "true" }) else { return false }
        for _ in 0..<spaces.desktopCount() where readState()["selectedSpaceIndex"] != "\(space)" {
            let before = readState()["selectedSpaceIndex"]
            tab([.maskCommand, .maskAlternate])
            _ = waitFor(timeout: 2) { readState()["selectedSpaceIndex"] != before }
        }
        postFlagsChanged(flags: .maskCommand)
        for _ in 0..<20 where selectedStageWindowID() != "\(windowID)" {
            let before = selectedStageWindowID()
            tab(.maskCommand)
            guard waitFor(timeout: 2, { selectedStageWindowID() != before }) else { break }
        }
        return selectedStageWindowID() == "\(windowID)"
    }

    let chosen = openOverlay(selecting: 1)
    let switchCursor = eventCursor()
    postFlagsChanged(flags: [])
    var earlyRaise: String?
    let switched = waitFor(timeout: 8) {
        earlyRaise = events(since: switchCursor) {
            $0["event"] == "space_window_raised_before_reveal" && $0["windowID"] == "\(windowID)"
        }.last?["accepted"] ?? earlyRaise
        return spaces.currentDesktopIndex() == 1 && readState()["activeSpaceIndex"] == "1"
            && readState()["overlayVisible"] == "false" && earlyRaise != nil
    }

    let selected = openOverlay(selecting: 1)

    let closeCursor = eventCursor()
    postKeyDown(keyCode: CGKeyCode(kVK_ANSI_W), flags: .maskCommand)
    postKeyUp(keyCode: CGKeyCode(kVK_ANSI_W), flags: .maskCommand)
    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
    postKeyUp(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
    postFlagsChanged(flags: [])
    let closeEvent = { (name: String) -> UInt64? in
        events(since: closeCursor) { $0["event"] == name && $0["windowID"] == "\(windowID)" }
            .first?["uptimeNanoseconds"].flatMap(UInt64.init)
    }
    var closeAsked: UInt64?
    var closeRefused: UInt64?
    let closeSettled = waitFor(timeout: 10) {
        closeAsked = closeEvent("close_selected_window") ?? closeAsked
        closeRefused = closeEvent("close_selected_window_refused") ?? closeRefused
        return closeAsked != nil && closeRefused != nil && readState()["overlayVisible"] == "false"
    }
    let stalls = healthEvents().dropFirst(stallsBefore).filter { $0["event"] == "main_run_loop_stalled" }
    info("  Stopped app: pid=\(pid) window=\(windowID) chosen=\(chosen) switched=\(switched) "
        + "earlyRaise=\(earlyRaise ?? "none") selected=\(selected) "
        + "closeAsked=\(closeAsked != nil) closeRefused=\(closeRefused != nil) "
        + "settled=\(closeSettled) stalls=\(stalls)")

    test(switchCheck) { chosen && switched && earlyRaise == "unanswered" }
    test(closeCheck) { selected && closeSettled }
    test(stallCheck) {
        switched && closeSettled && !stalls.contains {
            (Double($0["milliseconds"] ?? "") ?? 0) >= unansweredRequestMilliseconds
        }
    }
}
