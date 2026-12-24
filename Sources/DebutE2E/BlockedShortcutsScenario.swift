import AppKit
import Carbon.HIToolbox
import DebutCore

/// Any process that turns on Secure Input hides key presses from Debut's tap on the whole Mac, a
/// background one included, so the harness is as good a holder as an app with a password field.
@MainActor
func scenario_blocked_shortcuts() {
    header("Shortcuts while another process holds Secure Input")
    let quietCheck = "A short Secure Input, as when typing a password, shows nothing"
    let pillCheck = "Reaching for a shortcut while Secure Input stays on shows why nothing happens"
    let recoveryCheck = "Command-Tab opens the overlay again once Secure Input is off, and the block is recorded"

    guard !IsSecureEventInputEnabled() else {
        for check in [quietCheck, pillCheck, recoveryCheck] {
            skipTest(check, reason: "Another process on this host already holds Secure Input")
        }
        return
    }

    func blockEvents(since cursor: UInt64) -> [[String: String]] {
        events(since: cursor) { $0["event"]?.hasPrefix("shortcuts_") == true }
    }

    func pillIsOnScreen() -> Bool {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard window[kCGWindowOwnerName as String] as? String == "Debut",
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.statusWindow)),
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else { return false }
            let widerThanTheMenuBarIcon = rect.width > 120
            return widerThanTheMenuBarIcon
        }
    }

    func pressOption() {
        postFlagsChanged(flags: .maskAlternate)
        postFlagsChanged(flags: [])
    }

    let quietCursor = eventCursor()
    EnableSecureEventInput()
    wait(1)
    pressOption()
    DisableSecureEventInput()
    wait(6)
    let quietEvents = blockEvents(since: quietCursor)
    test(quietCheck) { quietEvents.isEmpty && !pillIsOnScreen() }

    let cursor = eventCursor()
    EnableSecureEventInput()
    let blocked = waitFor(timeout: 15) { blockEvents(since: cursor).contains { $0["event"] == "shortcuts_blocked" } }
    let pillBeforeAttempt = pillIsOnScreen()
    pressOption()
    let pillShown = waitFor(timeout: 5) { pillIsOnScreen() }
    wait(0.4)
    _ = takeScreenshot("shortcuts_blocked_pill")
    DisableSecureEventInput()

    var recorded: [String: String]?
    let recovered = waitFor(timeout: 5) {
        recorded = blockEvents(since: cursor).last { $0["event"] == "shortcuts_unblocked" }
        return recorded != nil && !pillIsOnScreen()
    }
    postFlagsChanged(flags: .maskCommand)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
    postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
    let overlayOpened = waitFor(timeout: 8) { readState()["overlayVisible"] == "true" }
    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
    postKeyUp(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
    postFlagsChanged(flags: [])
    _ = waitFor(timeout: 5) { readState()["overlayVisible"] == "false" }

    info("  Blocked shortcuts: quiet=\(quietEvents) blocked=\(blocked) pillBefore=\(pillBeforeAttempt) "
        + "pillShown=\(pillShown) recovered=\(recovered) recorded=\(recorded ?? [:]) overlay=\(overlayOpened)")
    test(pillCheck) { blocked && !pillBeforeAttempt && pillShown }
    test(recoveryCheck) {
        recovered && overlayOpened && recorded?["attempted"] == "true"
            && (Double(recorded?["seconds"] ?? "") ?? 0) >= 5
    }
}
