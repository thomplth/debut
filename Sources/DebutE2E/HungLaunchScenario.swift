import AppKit
import ApplicationServices
import CoreGraphics
import DebutCore

/// Debut asked each launching app to report its windows from the main thread, with macOS's default
/// 1.5s wait, so an app that hung while starting froze the switcher with it.
@MainActor
func scenario_hung_launch() {
    header("An app that hangs while it launches")
    let stallCheck = "Debut's main thread keeps running while a launching app answers nothing"
    let trackingCheck = "The app's window is tracked once it answers again"

    func skipAll(_ reason: String) {
        for check in [stallCheck, trackingCheck] { skipTest(check, reason: reason) }
    }

    /// Below the 1.5s a single unanswered registration used to hold the main thread, and above
    /// what a loaded runner adds to ordinary work.
    let unansweredRegistrationMilliseconds = 1_400.0

    let healthFile = DebutCore.applicationSupportDirectory.appendingPathComponent("health.jsonl")

    func healthEvents() -> [[String: String]] {
        ((try? String(contentsOf: healthFile, encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
    }

    guard let bundle = HungLaunchFixture.makeBundle() else {
        skipAll("The hung-launch fixture bundle could not be written")
        return
    }
    guard !healthEvents().isEmpty else {
        skipAll("This build records no main run-loop stalls")
        return
    }
    let eventsBefore = healthEvents().count

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    configuration.createsNewApplicationInstance = true
    configuration.arguments = [HungLaunchFixture.subcommand]
    let launched = LockedBox<NSRunningApplication>()
    NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { application, _ in
        launched.store(application)
    }
    let fixtureIsRunning = {
        NSRunningApplication.runningApplications(withBundleIdentifier: HungLaunchFixture.bundleIdentifier).first
    }
    guard waitFor(timeout: 20, { fixtureIsRunning() != nil }), let fixture = fixtureIsRunning() else {
        skipAll("The hung-launch fixture did not launch")
        return
    }
    defer { fixture.forceTerminate() }
    let pid = fixture.processIdentifier

    func windowReadMilliseconds() -> Double {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 1)
        var windows: CFTypeRef?
        let started = DispatchTime.now().uptimeNanoseconds
        _ = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows)
        return Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    }

    func fixtureWindowID() -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
                && $0[kCGWindowName as String] as? String == HungLaunchFixture.title
        }.flatMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }

    let hung = waitFor(timeout: 5) { windowReadMilliseconds() >= 900 }
    let answered = waitFor(timeout: HungLaunchFixture.hang * 3) { windowReadMilliseconds() < 500 }
    let tracked = waitFor(timeout: 15) {
        guard let windowID = fixtureWindowID() else { return false }
        return SpaceController.decodeWindowIDs(readState()["windowIDsBySpace"] ?? "")
            .contains { $0.contains(windowID) }
    }
    let stalls = healthEvents().dropFirst(eventsBefore).filter { $0["event"] == "main_run_loop_stalled" }
    info("  Hung launch: pid=\(pid) hung=\(hung) answered=\(answered) tracked=\(tracked) stalls=\(stalls)")
    guard hung, answered else {
        skipAll("The fixture never went from hung to answering")
        return
    }

    test(stallCheck) {
        !stalls.contains { (Double($0["milliseconds"] ?? "") ?? 0) >= unansweredRegistrationMilliseconds }
    }
    test(trackingCheck) { tracked }
}
