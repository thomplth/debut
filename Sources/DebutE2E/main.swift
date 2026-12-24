import AXPrivate
import AppKit
import Carbon.HIToolbox
import DebutCore
import Foundation
import ImageIO
import ScreenCaptureKit

// A piped, non-tty stdout is fully block-buffered by default, so a crash mid-run drops the
// entire unflushed buffer — exactly the blind spot that hid where switch-to-desktop segfaulted.
setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Output

nonisolated(unsafe) var passCount = 0
nonisolated(unsafe) var failCount = 0
nonisolated(unsafe) var skipCount = 0
nonisolated(unsafe) var totalCount = 0
nonisolated(unsafe) var currentSection = ""
nonisolated(unsafe) var currentScenario = ""
nonisolated(unsafe) var currentGroup = ""
nonisolated(unsafe) var recordedScenarios: [[String: String]] = []
nonisolated(unsafe) var recordedChecks: [[String: String]] = []
let environment = ProcessInfo.processInfo.environment
let isRemoteCI = environment["DEBUT_E2E_REMOTE"] == "1"
let isGitHubHosted = environment["GITHUB_ACTIONS"] == "true"
let skipsSyntheticDrags = isGitHubHosted
let hostedDragTests: Set<String> = [
    "Dropping a window updates the source and destination space models",
    "The refreshed destination stage supports an immediate reverse drag",
]

// Disposable runners tell the app to skip live capture, so these assertions can only ever see
// empty previews there. Running them anyway is what kept the hosted suite permanently red.
let previewsDisabled = environment["DEBUT_DISABLE_WINDOW_PREVIEWS"] == "1"
let previewCaptureTests: Set<String> = [
    "Window previews contain non-uniform captured pixels",
]

var onboardingApplication: NSRunningApplication?

// Provisioning is a separate invocation rather than a step of the suite, because the desktops
// have to exist before Debut launches and builds its space list. It is never implied: the suite
// also runs against the developer's own session, where silently adding desktops would be a
// change to the user's machine rather than to a fixture.
if CommandLine.arguments.contains(StalledFocusFixture.subcommand) {
    StalledFocusFixture.run()
}

if CommandLine.arguments.contains(HungLaunchFixture.subcommand) {
    HungLaunchFixture.run()
}

if CommandLine.arguments.contains(ClickToKeyFixture.subcommand) {
    ClickToKeyFixture.run()
}

if CommandLine.arguments.dropFirst().first == "provision-desktops" {
    let target = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 3
    exit(DesktopProvisioning.ensureDesktops(target) ? 0 : 1)
}

if CommandLine.arguments.dropFirst().first == "desktop-count" {
    print(SpaceService().userDesktops().count)
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "reset-desktops" {
    exit(DesktopProvisioning.resetToSingleDesktop() ? 0 : 1)
}

func color(_ text: String, _ code: Int) -> String { "\u{001B}[\(code)m\(text)\u{001B}[0m" }
func pass(_ msg: String) { print(color("  PASS", 32) + "  \(msg)") }
func fail(_ msg: String) { print(color("  FAIL", 31) + "  \(msg)") }
func skip(_ msg: String) { print(color("  SKIP", 33) + "  \(msg)") }
func info(_ msg: String) { print(color("  INFO", 36) + "  \(msg)") }
func header(_ msg: String) {
    currentSection = msg
    print("\n" + color("=== \(msg) ===", 1))
}

/// Each invocation (the suite, or one onboarding probe) writes its own file, so the run report can
/// name every check and its section rather than parse colored log lines. Rewritten after every
/// check, so a crash still leaves the results up to it.
let checkResultsFile: URL = {
    let arguments = CommandLine.arguments.dropFirst()
    let invocation = arguments.first.map { $0.hasPrefix("--") } ?? true
        ? "suite" : arguments.joined(separator: "-")
    return URL(fileURLWithPath: "/tmp/debut-e2e-results")
        .appendingPathComponent("\(invocation).json")
}()

func recordCheck(_ name: String, status: String, reason: String? = nil) {
    var check = ["section": currentSection, "name": name, "status": status]
    if !currentScenario.isEmpty {
        check["scenario"] = currentScenario
        check["group"] = currentGroup
    }
    if let reason { check["reason"] = reason }
    recordedChecks.append(check)
    writeCheckResults()
}

/// A scenario's own outcome: ran, not_selected, or setup_failed when base state could not be
/// restored before it. Not selecting a scenario is recorded, never silently omitted.
func recordScenario(_ scenario: E2EScenarioDescriptor, status: String) {
    recordedScenarios.append(["id": scenario.id, "group": scenario.group.rawValue, "status": status])
    writeCheckResults()
}

func writeCheckResults() {
    let invocation = checkResultsFile.deletingPathExtension().lastPathComponent
    guard let data = try? JSONSerialization.data(
        withJSONObject: [
            "invocation": invocation, "checks": recordedChecks, "scenarios": recordedScenarios,
        ],
        options: [.prettyPrinted, .sortedKeys]
    ) else { return }
    try? FileManager.default.createDirectory(
        at: checkResultsFile.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try? data.write(to: checkResultsFile)
}

func skipTest(_ name: String, reason: String) {
    totalCount += 1
    skipCount += 1
    skip(name)
    info("  \(reason)")
    recordCheck(name, status: "skipped", reason: reason)
}

func skipDragTest(_ name: String) {
    skipTest(
        name,
        reason: "GitHub-hosted macOS does not deliver synthetic drag gestures; run this check in Tart"
    )
}

func test(_ name: String, _ body: () -> Bool) {
    if skipsSyntheticDrags && hostedDragTests.contains(name) {
        skipDragTest(name)
        return
    }
    if previewsDisabled && previewCaptureTests.contains(name) {
        skipTest(
            name,
            reason: "Live preview capture is disabled in this environment; run this check locally"
        )
        return
    }
    totalCount += 1
    if body() { passCount += 1; pass(name); recordCheck(name, status: "passed") }
    else {
        failCount += 1; fail(name); recordCheck(name, status: "failed")
        let failureURL = URL(fileURLWithPath: "/tmp/debut-e2e-screenshots/failure-\(totalCount).json")
        if let data = try? Data(contentsOf: diagnosticFile) { try? data.write(to: failureURL) }
    }
}

// Keep these harness decisions callable without posting global input. The self-check mode below
// exercises the actual functions used by the desktop scenarios.
func selectionReturned(
    to original: String?,
    from advanced: String?,
    readIndex: () -> String?,
    pause: () -> Void
) -> Bool {
    guard let original, let advanced, original != advanced else { return false }
    for _ in 0..<10 {
        if readIndex() == original { return true }
        pause()
    }
    return false
}

func reportDragGeometryFailure(
    _ name: String,
    reason: String,
    record: (String, () -> Bool) -> Void = test
) {
    record(name) {
        info("  \(reason)")
        return false
    }
}

/// `nil` means the value names no profile. Reading it as ordinary would quietly run the shorter
/// sweep for a typo of `full`.
func isFullMoveDurationProfile(_ value: String?) -> Bool? {
    switch value {
    case nil, "ordinary": false
    case "full": true
    default: nil
    }
}

func moveDurationValues(full: Bool) -> [Int] {
    if full { return Array(stride(from: 0, through: 400, by: 10)) }
    return [0, 10, 40, 50, 60, 70, 80, 150, 400]
}

func reportedAspect(for windowID: CGWindowID, in state: [String: String]) -> CGFloat? {
    let identifiers = SpaceController.decodeWindowIDs(state["windowIDsBySpace"] ?? "")
    let aspects = SpaceController.decodeWindowAspects(state["windowAspectsBySpace"] ?? "")
    for (spaceIndex, windows) in identifiers.enumerated() {
        guard let windowIndex = windows.firstIndex(of: windowID) else { continue }
        guard aspects.indices.contains(spaceIndex), aspects[spaceIndex].indices.contains(windowIndex) else {
            return nil
        }
        return aspects[spaceIndex][windowIndex]
    }
    return nil
}

func firstReconciliationContains(
    expected: [[CGWindowID]], event: [String: String]
) -> Bool {
    guard expected.contains(where: { !$0.isEmpty }),
          let encoded = event["windowIDsBySpace"] else { return false }
    let actual = SpaceController.decodeWindowIDs(encoded)
    return expected.enumerated().allSatisfy { index, windows in
        actual.indices.contains(index) && Set(windows).isSubset(of: Set(actual[index]))
    }
}

/// WindowServer can reach the desktop before the coalesced diagnostic snapshot is written.
/// Both signals must arrive within the same bounded wait; checking the claim afterwards races
/// a successful switch and reports it as a failure.
func waitForClaimedNavigation(
    isAtEndpoint: @escaping () -> Bool,
    wasClaimed: @escaping () -> Bool,
    waitUntil: (() -> Bool) -> Bool
) -> Bool {
    waitUntil { isAtEndpoint() && wasClaimed() }
}

// MARK: - Diagnostic file

let diagnosticFile: URL = DebutCore.applicationSupportDirectory
    .appendingPathComponent("diagnostic.json")

let settingsFile: URL = diagnosticFile
    .deletingLastPathComponent()
    .appendingPathComponent("settings.json")

if CommandLine.arguments.dropFirst().first == "--harness-self-check" {
    var failures: [String] = []
    func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() { failures.append(label) }
    }
    expect(selectionReturned(to: "0", from: "1", readIndex: { "0" }, pause: {}),
           "reverse navigation accepts the original selected index")
    expect(!selectionReturned(to: "0", from: "1", readIndex: { "1" }, pause: {}),
           "reverse navigation rejects an unchanged selection")
    expect(!selectionReturned(to: "0", from: "1", readIndex: { "2" }, pause: {}),
           "reverse navigation rejects a different selection")
    expect(!selectionReturned(to: nil, from: "1", readIndex: { "0" }, pause: {}),
           "reverse navigation requires a known original selection")
    var recordedDragFailure: (name: String, result: Bool)?
    reportDragGeometryFailure("missing drag path", reason: "deliberately unavailable geometry") {
        name, check in recordedDragFailure = (name, check())
    }
    expect(recordedDragFailure?.name == "missing drag path" && recordedDragFailure?.result == false,
           "drag geometry failure reaches the failing test recorder")
    expect(moveDurationValues(full: false) == [0, 10, 40, 50, 60, 70, 80, 150, 400],
           "ordinary duration profile retains all risk boundaries")
    expect(moveDurationValues(full: true) == Array(stride(from: 0, through: 400, by: 10)),
           "full duration profile retains the entire slider range")
    expect(isFullMoveDurationProfile(nil) == false,
           "an unset duration profile runs the ordinary sweep")
    expect(isFullMoveDurationProfile("ordinary") == false,
           "the ordinary duration profile runs the ordinary sweep")
    expect(isFullMoveDurationProfile("full") == true,
           "the full duration profile runs the full sweep")
    expect(isFullMoveDurationProfile("quick") == nil && isFullMoveDurationProfile("") == nil,
           "an unknown duration profile is rejected rather than read as ordinary")
    var overviewOpen = true
    var overviewToggles = 0
    expect(dismissSystemWindowOverview(
        isActive: { overviewOpen }, pressEscape: { overviewOpen = false },
        toggle: { overviewToggles += 1 }, waitUntil: { $0() }
    ) && overviewToggles == 0, "an overview that Escape closes is not toggled again")
    overviewOpen = true
    expect(dismissSystemWindowOverview(
        isActive: { overviewOpen }, pressEscape: {},
        toggle: { overviewToggles += 1; overviewOpen = false }, waitUntil: { $0() }
    ) && overviewToggles == 1, "an overview that ignores Escape is toggled closed")
    overviewOpen = true
    expect(!dismissSystemWindowOverview(
        isActive: { overviewOpen }, pressEscape: {}, toggle: {}, waitUntil: { $0() }
    ), "an overview that never closes is reported rather than assumed gone")
    let shapeState = ["windowIDsBySpace": "10,20;30", "windowAspectsBySpace": "1.0000,1.5000;2.0000"]
    expect(reportedAspect(for: 20, in: shapeState) == 1.5,
           "resize checks the target window rather than another aspect")
    expect(reportedAspect(for: 99, in: shapeState) == nil,
           "resize rejects an unrelated window's aspect")
    expect(firstReconciliationContains(expected: [[10], [20]], event: ["windowIDsBySpace": "10;20"]),
           "startup evidence includes the expected windows on their desktops")
    expect(!firstReconciliationContains(expected: [[10], [20]], event: ["windowIDsBySpace": "10;30"]),
           "startup evidence rejects a same-count replacement window")
    expect(!firstReconciliationContains(expected: [[10], [20]], event: ["windowIDsBySpace": "20;10"]),
           "startup evidence rejects windows on the wrong desktops")
    var navigationSample = 0
    expect(waitForClaimedNavigation(
        isAtEndpoint: { true },
        wasClaimed: { navigationSample >= 2 },
        waitUntil: { condition in
            for sample in 0..<3 {
                navigationSample = sample
                if condition() { return true }
            }
            return false
        }
    ), "navigation waits for a delayed diagnostic after the desktop arrives")
    expect(!waitForClaimedNavigation(
        isAtEndpoint: { true }, wasClaimed: { false }, waitUntil: { $0() }
    ), "navigation rejects an endpoint without a claim from the tested input")
    expect(!waitForClaimedNavigation(
        isAtEndpoint: { false }, wasClaimed: { true }, waitUntil: { $0() }
    ), "navigation rejects a claimed input that never reaches its endpoint")
    // Suite selection is parsed before anything touches the session, so these decide what runs.
    expect(parseE2EInvocation([]) == .success(.suite(groups: nil)),
           "no arguments runs every group in the legacy order")
    expect(parseE2EInvocation(["--groups", "drag-drop,smoke"])
               == .success(.suite(groups: [.dragDrop, .smoke])),
           "--groups keeps the requested order")
    expect(parseE2EInvocation(["--groups", "smoke,smoke"]) == .success(.suite(groups: [.smoke])),
           "a repeated group runs once")
    expect(parseE2EInvocation(["--list"]) == .success(.list), "--list lists")
    expect(parseE2EInvocation(["--plan", "--groups", "fullscreen"])
               == .success(.plan(groups: [.fullscreen])),
           "--plan names the selection without running it")
    expect((try? parseE2EInvocation(["--groups", "nonsense"])?.get()) == nil,
           "an unknown group is an error, not an empty run")
    expect((try? parseE2EInvocation(["--groups"])?.get()) == nil,
           "--groups needs a value")
    expect((try? parseE2EInvocation(["--groups", ""])?.get()) == nil,
           "a selection of nothing is an error")
    expect((try? parseE2EInvocation(["--frobnicate"])?.get()) == nil,
           "an unknown option is an error")
    expect(parseE2EInvocation(["switch-to-desktop", "0"]) == nil,
           "subcommands are left to their own handlers")
    expect(parseE2EInvocation(["--scenarios", "prepared-arrival"])
               == .success(.suite(groups: nil, scenarios: ["prepared-arrival"])),
           "--scenarios selects single scenarios")
    expect((try? parseE2EInvocation(["--scenarios", "no-such-scenario"])?.get()) == nil,
           "an unknown scenario is an error, not an empty run")
    expect((try? parseE2EInvocation(["--scenarios"])?.get()) == nil,
           "--scenarios needs a value")
    expect((try? parseE2EInvocation(["--scenarios", ","])?.get()) == nil,
           "a scenario selection of nothing is an error")
    expect(plannedScenarios(groups: nil, scenarios: ["prepared-arrival"]).map(\.id)
               == ["prepared-arrival"],
           "a scenario selection runs only those scenarios")
    expect(plannedScenarios(groups: nil, scenarios: ["window-drop", "baseline"]).map(\.id)
               == ["baseline", "window-drop"],
           "selected scenarios run in catalog order")
    expect(plannedScenarios(groups: [.smoke], scenarios: ["window-drop"]).map(\.id)
               == ["baseline", "window-drop"],
           "groups and scenarios combine")
    expect(plannedScenarios(groups: [.windowMoves, .smoke]).map(\.group)
               == plannedScenarios(groups: [.windowMoves]).map(\.group)
               + plannedScenarios(groups: [.smoke]).map(\.group),
           "groups run in the requested order")
    expect(Set(e2eScenarioCatalog.map(\.group)) == Set(E2EGroup.allCases),
           "every group owns at least one scenario")
    expect(Set(e2eScenarioCatalog.map(\.id)).count == e2eScenarioCatalog.count,
           "scenario IDs are unique")
    for failure in failures { print("SELF-CHECK FAIL: \(failure)") }
    if failures.isEmpty { print("E2E harness self-check passed") }
    exit(failures.isEmpty ? 0 : 1)
}

func readState() -> [String: String] {
    guard let data = try? Data(contentsOf: diagnosticFile),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let state = json["state"] as? [String: String]
    else { return [:] }
    return state
}

func selectedStageWindowID(in state: [String: String]? = nil) -> String? {
    let state = state ?? readState()
    let rows = (state["windowIDsBySpace"] ?? "")
        .split(separator: ";", omittingEmptySubsequences: false)
    guard let row = Int(state["selectedSpaceIndex"] ?? ""), rows.indices.contains(row),
          let column = Int(state["selectedWindowIndex"] ?? "") else { return nil }
    let windows = rows[row].split(separator: ",")
    return windows.indices.contains(column) ? String(windows[column]) : nil
}

/// diagnostic.json keeps only its newest 100 events, so counting matches before and after an
/// action is not monotonic: each new event can evict an old match and leave the count unchanged.
/// A fullscreen Control-arrow round trip read "7-7" after both switches had landed. Mark a point
/// in time instead and ask for events after it; every event carries the shared uptime clock.
func eventCursor() -> UInt64 {
    readEvents().compactMap { $0["uptimeNanoseconds"].flatMap(UInt64.init) }.max() ?? 0
}

func events(
    since cursor: UInt64,
    where matches: ([String: String]) -> Bool = { _ in true }
) -> [[String: String]] {
    readEvents().filter {
        ($0["uptimeNanoseconds"].flatMap(UInt64.init) ?? 0) > cursor && matches($0)
    }
}

func readEvents() -> [[String: String]] {
    guard let data = try? Data(contentsOf: diagnosticFile),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let events = json["events"] as? [[String: String]]
    else { return [] }
    return events
}

// Checked before the screenshot directory below is cleared, so a rejected run changes nothing.
guard let fullMoveDurationProfile = isFullMoveDurationProfile(environment["DEBUT_E2E_DURATION_PROFILE"]) else {
    FileHandle.standardError.write(Data(
        "DEBUT_E2E_DURATION_PROFILE must be ordinary or full, not '\(environment["DEBUT_E2E_DURATION_PROFILE"] ?? "")'.\n".utf8
    ))
    exit(2)
}

// Suite options are settled before the screenshot directory is cleared or anything launches:
// listing, planning and bad options never touch the session.
let e2eInvocation: E2EInvocation? = {
    guard let parsed = parseE2EInvocation(Array(CommandLine.arguments.dropFirst())) else { return nil }
    switch parsed {
    case .failure(let error):
        FileHandle.standardError.write(Data("\(error.message)\n".utf8))
        exit(2)
    case .success(let invocation):
        return invocation
    }
}()
switch e2eInvocation {
case .list?:
    printScenarioCatalog()
    exit(0)
case .plan(let groups, let scenarios)?:
    printScenarioPlan(groups: groups, scenarios: scenarios)
    exit(0)
case .suite?:
    // The suite posts global input, launches and quits apps and rewrites Debut's settings. Only a
    // disposable session may say it is one; the developer's own desktop never should.
    guard environment["DEBUT_E2E_DISPOSABLE_SESSION"] == "1" else {
        FileHandle.standardError.write(Data(("The E2E suite drives the whole session. Run it in the "
            + "headless Tart VM (scripts/tart-e2e.sh run), or set DEBUT_E2E_DISPOSABLE_SESSION=1 "
            + "only in a disposable session.\n").utf8))
        exit(2)
    }
case nil:
    break
}

// MARK: - Screenshot

let capturesGlassVariants = CommandLine.arguments.dropFirst().first
    == "capture-desktop-indicator-glass"

let screenshotDir: URL = {
    let dir = URL(fileURLWithPath: "/tmp/debut-e2e-screenshots")
    if !capturesGlassVariants { try? FileManager.default.removeItem(at: dir) }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

let screenRecordingAvailable = CGPreflightScreenCaptureAccess()

func takeScreenshot(_ name: String) -> String {
    let url = screenshotDir.appendingPathComponent("\(name).png")
    let result = LockedBox<CGImage>()
    let finished = DispatchSemaphore(value: 0)
    let filter = displayCaptureFilter
    Task.detached {
        defer { finished.signal() }
        guard let filter else { return }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(CGDisplayBounds(CGMainDisplayID()).width * 2)
        configuration.height = Int(CGDisplayBounds(CGMainDisplayID()).height * 2)
        configuration.showsCursor = true
        if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter.filter, configuration: configuration) {
            result.store(image)
        }
    }
    _ = finished.wait(timeout: .now() + 10)
    if let image = result.load(),
       let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { info("  Screenshot: \(url.path)") }
    } else {
        info("  Screenshot unavailable from ScreenCaptureKit")
    }
    return url.path
}

/// The pixels of one screen region, detached from the frame they came from so a burst of samples
/// does not retain a burst of full-screen images.
struct SampledRegion {
    let width: Int
    let height: Int
    let pixels: [UInt8]
    let bitmapInfo: UInt32
}

func sampleRegion(
    of image: CGImage,
    centeredAt screenPoint: CGPoint,
    cropSizeInPoints: CGSize
) -> SampledRegion? {
    let displayBounds = CGDisplayBounds(CGMainDisplayID())
    let scaleX = CGFloat(image.width) / displayBounds.width
    let scaleY = CGFloat(image.height) / displayBounds.height
    let crop = CGRect(
        x: (screenPoint.x - cropSizeInPoints.width / 2) * scaleX,
        y: (screenPoint.y - cropSizeInPoints.height / 2) * scaleY,
        width: cropSizeInPoints.width * scaleX,
        height: cropSizeInPoints.height * scaleY
    ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard crop.width > 0, crop.height > 0, let cropped = image.cropping(to: crop) else { return nil }

    let width = cropped.width
    let height = cropped.height
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    guard let context = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
    return SampledRegion(
        width: width,
        height: height,
        pixels: pixels,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
}

func changedPixelRatio(from before: SampledRegion, to after: SampledRegion) -> Double? {
    guard before.width == after.width, before.height == after.height else { return nil }
    var changedPixels = 0
    for offset in stride(from: 0, to: before.pixels.count, by: 4) {
        let difference = (0..<3).reduce(0) { sum, channel in
            sum + abs(Int(before.pixels[offset + channel]) - Int(after.pixels[offset + channel]))
        }
        if difference >= 24 {
            changedPixels += 1
        }
    }
    return Double(changedPixels) / Double(before.width * before.height)
}

func changedPixelRatio(
    from beforePath: String,
    to afterPath: String,
    centeredAt screenPoint: CGPoint,
    cropSizeInPoints: CGSize
) -> Double? {
    guard let beforeSource = CGImageSourceCreateWithURL(
        URL(fileURLWithPath: beforePath) as CFURL,
        nil
    ),
        let afterSource = CGImageSourceCreateWithURL(
            URL(fileURLWithPath: afterPath) as CFURL,
            nil
        ),
        let before = CGImageSourceCreateImageAtIndex(beforeSource, 0, nil),
        let after = CGImageSourceCreateImageAtIndex(afterSource, 0, nil),
        before.width == after.width,
        before.height == after.height,
        let beforeRegion = sampleRegion(
            of: before,
            centeredAt: screenPoint,
            cropSizeInPoints: cropSizeInPoints
        ),
        let afterRegion = sampleRegion(
            of: after,
            centeredAt: screenPoint,
            cropSizeInPoints: cropSizeInPoints
        )
    else { return nil }
    return changedPixelRatio(from: beforeRegion, to: afterRegion)
}

// MARK: - In-process frame sampling

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func store(_ value: Value?) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func load() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct SendableContentFilter: @unchecked Sendable {
    let filter: SCContentFilter
}

/// Timing an animation with `screencapture` measures the spawn, not the motion: the subprocess
/// costs 30-50ms on a developer machine and enough on a loaded runner to land past the end of a
/// transition that lasts a third of a second. ScreenCaptureKit answers in-process, cheaply enough
/// to sample a whole animation rather than bet on one instant. Enumerating shareable content is
/// the expensive part and the display cannot change during a run, so it is resolved once.
let displayCaptureFilter: SendableContentFilter? = {
    let box = LockedBox<SendableContentFilter>()
    let semaphore = DispatchSemaphore(value: 0)
    // Detached, because top-level code is main-actor isolated and an inherited task would need
    // the thread this wait is holding.
    Task.detached {
        defer { semaphore.signal() }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ) else { return }
        let display = content.displays.first { $0.displayID == CGMainDisplayID() }
            ?? content.displays.first
        guard let display else { return }
        box.store(SendableContentFilter(
            filter: SCContentFilter(display: display, excludingWindows: [])
        ))
    }
    _ = semaphore.wait(timeout: .now() + 10)
    return box.load()
}()

@MainActor
func captureDesktopIndicatorGlassVariants() -> Bool {
    guard let screen = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() })
            ?? NSScreen.main
    else {
        fail("Could not find a display for desktop indicator glass captures")
        return false
    }

    let backdrop = NSWindow(
        contentRect: screen.frame,
        styleMask: .borderless,
        backing: .buffered,
        defer: false
    )
    backdrop.level = .normal
    backdrop.isOpaque = true
    backdrop.hasShadow = false
    backdrop.ignoresMouseEvents = true
    backdrop.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    backdrop.setFrame(screen.frame, display: true)
    backdrop.orderFrontRegardless()

    let presentation = DesktopSwitchIndicatorPresentation(
        stackID: "glass-capture",
        displayID: screen.displayID,
        displayName: "Tart Display",
        desktopPosition: 2,
        desktopCount: 4
    )
    var succeeded = true

    for glassStyle in GlassStyle.allCases {
        var settings = AppSettings()
        settings.previewAppearance.glassStyle = glassStyle
        let overlayModel = StageOverlayViewModel(
            spaceManager: SpaceManager(),
            activeSpaceIndex: 0,
            selectedWindowIndex: 0,
            appearance: settings,
            forceDisplayStackIndicator: true
        )

        for (backgroundName, whiteValue) in [("dark", CGFloat(0.06)), ("light", CGFloat(0.94))] {
            backdrop.backgroundColor = NSColor(white: whiteValue, alpha: 1)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))

            let indicator = DesktopSwitchIndicatorWindow()
            indicator.present(
                presentation,
                on: screen,
                glassStyle: glassStyle,
                visibleDuration: 5
            )
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let indicatorName = "desktop_switch_indicator_\(glassStyle.rawValue.lowercased())_\(backgroundName)_tart"
            _ = takeScreenshot(indicatorName)
            succeeded = succeeded
                && FileManager.default.fileExists(
                    atPath: screenshotDir.appendingPathComponent("\(indicatorName).png").path
                )
            indicator.hideImmediately()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))

            let overlay = OverlayWindow()
            _ = overlay.update(viewModel: overlayModel)
            overlay.showOverlay(revealDuration: 0)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let overlayName = "overlay_glass_\(glassStyle.rawValue.lowercased())_\(backgroundName)_tart"
            _ = takeScreenshot(overlayName)
            succeeded = succeeded
                && FileManager.default.fileExists(
                    atPath: screenshotDir.appendingPathComponent("\(overlayName).png").path
                )
            overlay.orderOut(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
    }

    backdrop.orderOut(nil)
    return succeeded
}

if capturesGlassVariants {
    exit(captureDesktopIndicatorGlassVariants() ? 0 : 1)
}

/// Asking for one screenshot at a time samples an animation at whatever rate the host can answer a
/// round trip, and a hosted runner busy compositing the very motion being measured answered four
/// times across a third of a second. A stream is driven by the compositor instead, so the rate is
/// the screen's rather than the harness's, and it keeps recording while the main thread blocks
/// waiting for the model. Frames are cropped as they arrive, since retaining whole ones would
/// exhaust the pool the stream recycles.
final class MotionRecorder: NSObject, SCStreamOutput, @unchecked Sendable {
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue

    private let screenPoint: CGPoint
    private let cropSizeInPoints: CGSize
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.debut.e2e.motion-recorder")
    private var recorded: [(elapsed: TimeInterval, region: SampledRegion)] = []
    private var stream: SCStream?
    private var startedAt = Date()

    init(centeredAt screenPoint: CGPoint, cropSizeInPoints: CGSize) {
        self.screenPoint = screenPoint
        self.cropSizeInPoints = cropSizeInPoints
    }

    var frames: [(elapsed: TimeInterval, region: SampledRegion)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func start() -> Bool {
        guard let displayCaptureFilter else { return false }
        let filter = displayCaptureFilter.filter
        let configuration = SCStreamConfiguration()
        configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
        configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 8
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        guard (try? stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)) != nil
        else { return false }

        let started = LockedBox<Bool>()
        let semaphore = DispatchSemaphore(value: 0)
        startedAt = Date()
        stream.startCapture { error in
            started.store(error == nil)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10)
        guard started.load() == true else { return false }
        self.stream = stream
        return true
    }

    func stop() {
        guard let stream else { return }
        let semaphore = DispatchSemaphore(value: 0)
        stream.stopCapture { _ in semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + 10)
        self.stream = nil
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                  sampleBuffer,
                  createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let region = crop(pixelBuffer)
        else { return }

        let elapsed = Date().timeIntervalSince(startedAt)
        lock.lock()
        if recorded.count < 240 {
            recorded.append((elapsed, region))
        }
        lock.unlock()
    }

    private func crop(_ pixelBuffer: CVPixelBuffer) -> SampledRegion? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let bufferWidth = CVPixelBufferGetWidth(pixelBuffer)
        let bufferHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let displayBounds = CGDisplayBounds(CGMainDisplayID())
        let scaleX = CGFloat(bufferWidth) / displayBounds.width
        let scaleY = CGFloat(bufferHeight) / displayBounds.height
        let crop = CGRect(
            x: (screenPoint.x - cropSizeInPoints.width / 2) * scaleX,
            y: (screenPoint.y - cropSizeInPoints.height / 2) * scaleY,
            width: cropSizeInPoints.width * scaleX,
            height: cropSizeInPoints.height * scaleY
        ).integral.intersection(
            CGRect(x: 0, y: 0, width: bufferWidth, height: bufferHeight)
        )
        guard crop.width > 0, crop.height > 0 else { return nil }

        let originX = Int(crop.minX)
        let originY = Int(crop.minY)
        let width = Int(crop.width)
        let height = Int(crop.height)
        let source = base.assumingMemoryBound(to: UInt8.self)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { destination in
            guard let start = destination.baseAddress else { return }
            for row in 0..<height {
                memcpy(
                    start.advanced(by: row * width * 4),
                    source + (originY + row) * bytesPerRow + originX * 4,
                    width * 4
                )
            }
        }
        return SampledRegion(
            width: width,
            height: height,
            pixels: pixels,
            bitmapInfo: Self.bitmapInfo
        )
    }
}

func writeRegion(_ region: SampledRegion, named name: String) -> String? {
    var pixels = region.pixels
    let path = screenshotDir.appendingPathComponent("\(name).png").path
    guard let context = CGContext(
        data: &pixels,
        width: region.width,
        height: region.height,
        bitsPerComponent: 8,
        bytesPerRow: region.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: region.bitmapInfo
    ),
        let image = context.makeImage(),
        let destination = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: path) as CFURL,
            "public.png" as CFString,
            1,
            nil
        )
    else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    info("  Screenshot: \(path)")
    return path
}

// MARK: - Keyboard simulation

func postKeyDown(keyCode: CGKeyCode, flags: CGEventFlags = [], isAutoRepeat: Bool = false) {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) else { return }
    event.flags = flags
    if isAutoRepeat {
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
    }
    event.post(tap: .cgSessionEventTap)
}

/// ANSI digit keycodes are not contiguous — 6 and 5 are transposed, and 7, 8, 9 jump.
func digitKeyCode(_ digit: Int) -> CGKeyCode {
    let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                 kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
    return CGKeyCode(codes[digit - 1])
}

/// Posts the global quick-switch chord and waits for the desktop to actually land.
///
/// The settle afterwards is not padding. Instant far targets batch their adjacent gestures,
/// but later scenarios still must not inherit the final compositor/focus settling.
func quickSwitch(to index: Int, using service: SpaceService) -> Bool {
    let from = service.currentDesktopIndex()
    let modelBefore = readState()["activeSpaceIndex"] ?? "none"
    let switchesBefore = eventCursor()
    // The key-up is not symmetry for its own sake. Without it the digit stays logically held, so a
    // later press of the *same* digit arrives as an auto-repeat and never reaches the handler —
    // which is why each desktop could be reached exactly once per run, and why every switch back
    // read as a chord Debut had ignored.
    postQuickSwitch(to: index)
    let landed = waitFor { service.currentDesktopIndex() == index }
    wait(0.5)
    if !landed {
        // Whether Debut reported a switch separates a chord that never arrived from a gesture
        // the Dock did not honour, and those have nothing in common but the symptom.
        let switchesAfter = events(since: switchesBefore) { $0["event"] == "space_switched" }
        info("  Switch \(from.map(String.init) ?? "none") -> \(index) did not land; "
            + "Debut's active space was \(modelBefore) when asked, now "
            + "\(readState()["activeSpaceIndex"] ?? "none"); "
            + "reported \(switchesAfter.count) switch(es), "
            + "last: \(switchesAfter.last ?? [:]), now on "
            + "\(service.currentDesktopIndex().map(String.init) ?? "none")")
    }
    return landed
}

/// Posts one complete quick-switch chord without waiting for Dock. Burst checks use this to
/// put a second target inside the exact unconfirmed interval that used to append another
/// high-velocity gesture stream and overshoot the last desktop.
func postQuickSwitch(to index: Int) {
    let digit = digitKeyCode(index + 1)
    postKeyDown(keyCode: digit, flags: [.maskControl])
    postKeyUp(keyCode: digit, flags: [.maskControl])
}

func postKeyUp(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else { return }
    event.flags = flags
    event.post(tap: .cgSessionEventTap)
}

func postFlagsChanged(flags: CGEventFlags) {
    guard let event = CGEvent(source: nil) else { return }
    event.type = .flagsChanged
    event.flags = flags
    event.post(tap: .cgSessionEventTap)
}

/// The Tart guest script provisions this directory before the suite starts, but the hosted
/// runner's own fixtures live under `RUNNER_TEMP`, so on CI it exists only once a scenario has
/// made it. A scenario that wrote its fixture without creating it got no file and then asked
/// LaunchServices to open one that was not there.
func writeFixtureFile(named name: String, contents: String) -> URL {
    let directory = URL(fileURLWithPath: "/tmp/debut-e2e-fixtures")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let fixture = directory.appendingPathComponent(name)
    try? contents.write(to: fixture, atomically: true, encoding: .utf8)
    return fixture
}

func launchNewTextEditInstance(opening urls: [URL]) -> pid_t {
    guard let editor = NSWorkspace.shared.urlForApplication(
        withBundleIdentifier: "com.apple.TextEdit"
    ) else {
        info("TextEdit is not installed on this host")
        return -1
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    configuration.createsNewApplicationInstance = true
    let ready = DispatchSemaphore(value: 0)
    let result = LockedBox<pid_t>()
    let failure = LockedBox<String>()
    NSWorkspace.shared.open(urls, withApplicationAt: editor, configuration: configuration) {
        app, error in
        // Discarding this left a refused launch to surface as a bare `-1` pid in a later check.
        failure.store(error.map { String(describing: $0) })
        result.store(app?.processIdentifier ?? -1)
        ready.signal()
    }
    let signalled = ready.wait(timeout: .now() + 20) == .success
    guard let pid = result.load(), pid > 0 else {
        info("TextEdit refused to open \(urls.map(\.lastPathComponent).joined(separator: ", ")): "
            + (signalled ? (failure.load() ?? "no process and no error") : "timed out"))
        return -1
    }
    return pid
}

func postMouseMove(to point: CGPoint) {
    guard let event = CGEvent(
        mouseEventSource: nil,
        mouseType: .mouseMoved,
        mouseCursorPosition: point,
        mouseButton: .left
    ) else { return }
    event.post(tap: .cgSessionEventTap)
}

func postMouseClick(at point: CGPoint) {
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { continue }
        event.post(tap: .cgSessionEventTap)
        wait(0.08)
    }
}

func postHIDMouseClick(at point: CGPoint) {
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { continue }
        event.post(tap: .cghidEventTap)
        wait(0.1)
    }
}

func postMouseDrag(from start: CGPoint, to end: CGPoint) {
    guard !skipsSyntheticDrags else { return }

    guard let down = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseDown,
        mouseCursorPosition: start,
        mouseButton: .left
    ) else { return }
    down.post(tap: .cghidEventTap)
    wait(0.25)

    for step in 1...16 {
        let progress = CGFloat(step) / 16
        let point = CGPoint(
            x: start.x + (end.x - start.x) * progress,
            y: start.y + (end.y - start.y) * progress
        )
        guard let dragged = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDragged,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { continue }
        dragged.post(tap: .cghidEventTap)
        wait(0.06)
    }

    wait(0.15)

    guard let up = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseUp,
        mouseCursorPosition: end,
        mouseButton: .left
    ) else { return }
    up.post(tap: .cghidEventTap)
}

func postMouseDrag(from start: CGPoint, through edge: CGPoint, to end: CGPoint) {
    guard !skipsSyntheticDrags else { return }
    guard let down = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseDown,
        mouseCursorPosition: start,
        mouseButton: .left
    ) else { return }
    down.post(tap: .cghidEventTap)
    wait(0.25)

    func drag(to destination: CGPoint, from origin: CGPoint) {
        for step in 1...16 {
            let progress = CGFloat(step) / 16
            let point = CGPoint(
                x: origin.x + (destination.x - origin.x) * progress,
                y: origin.y + (destination.y - origin.y) * progress
            )
            guard let dragged = CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: point,
                mouseButton: .left
            ) else { continue }
            dragged.post(tap: .cghidEventTap)
            wait(0.04)
        }
    }

    drag(to: edge, from: start)
    wait(0.5)
    drag(to: end, from: edge)
    wait(0.15)
    guard let up = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseUp,
        mouseCursorPosition: end,
        mouseButton: .left
    ) else { return }
    up.post(tap: .cghidEventTap)
}

/// Holds the button through every point of `path`, which starts where the button goes down.
func postMouseDrag(path: [CGPoint]) {
    guard !skipsSyntheticDrags, let start = path.first, let end = path.last else { return }
    guard let down = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseDown,
        mouseCursorPosition: start,
        mouseButton: .left
    ) else { return }
    down.post(tap: .cghidEventTap)
    wait(0.25)
    for point in path.dropFirst() {
        guard let dragged = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDragged,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { continue }
        dragged.post(tap: .cghidEventTap)
        wait(0.06)
    }
    wait(0.15)
    guard let up = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseUp,
        mouseCursorPosition: end,
        mouseButton: .left
    ) else { return }
    up.post(tap: .cghidEventTap)
}

/// The pointer path that merges the held plate `sourceSpaceIndex` into `destinationSpaceIndex`,
/// from `pickup`, in screen coordinates and starting at `pickup`.
func plateMergePath(
    cardAspects: [[CGFloat?]],
    pickup: CGPoint,
    sourceSpaceIndex: Int,
    destinationSpaceIndex: Int
) -> [CGPoint]? {
    let reservesIndicator = ProcessInfo.processInfo.environment["DEBUT_FORCE_DISPLAY_STACK_INDICATOR"] == "1"
        || NSScreen.screens.count > 1
    let origin = CGPoint(x: overlayBounds.minX, y: overlayBounds.minY)
    return StageConstants.dragViewPlateMergePath(
        contentAspects: cardAspects,
        stageScale: CGFloat(interactionSettings.appearance(for: reportedCardStyle).stageScale),
        cardSpacing: CGFloat(interactionSettings.previewCardSpacing),
        containerSize: overlayBounds.size,
        reservesDisplayIndicator: reservesIndicator,
        from: CGPoint(x: pickup.x - origin.x, y: pickup.y - origin.y),
        sourceSpaceIndex: sourceSpaceIndex,
        destinationSpaceIndex: destinationSpaceIndex,
        cardStyle: reportedCardStyle,
        badgeGrowth: CGFloat(interactionSettings.badgeGrowth),
        wrapsRows: interactionSettings.commandTabWrapsRows
    ).map { [pickup] + $0.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) } }
}

func spaceWindowCounts(in state: [String: String]) -> [Int] {
    (state["windowCountsBySpace"] ?? "")
        .split(separator: ",")
        .compactMap { Int($0) }
}

/// The shape of every card the overlay is drawing, by space. Cards no longer all have the same
/// width, so the counts alone no longer say where one is. A window the running app never
/// measured, or a session with the setting off, leaves the card on the display's own shape.
func spaceCardAspects(in state: [String: String]) -> [[CGFloat?]] {
    // Every geometry helper reads card aspects first, so this is where the drawn card style is
    // learned: without Screen Recording the overlay draws icon slots, not preview cards.
    reportedCardStyle = OverlayCardStyle(rawValue: state["overlayCardStyle"] ?? "") ?? .previews
    let counts = spaceWindowCounts(in: state)
    let uniform = counts.map { [CGFloat?](repeating: nil, count: $0) }
    guard interactionSettings.adaptiveCardSizing else { return uniform }
    let aspects = SpaceController.decodeWindowAspects(state["windowAspectsBySpace"] ?? "")
    return aspects.map(\.count) == counts ? aspects : uniform
}

// Read before any geometry helper runs: top-level declarations in main.swift initialize in
// source order, so the hit tests below cannot reach a setting declared beneath them.
let interactionSettings = (try? StateStore().loadSettings()) ?? AppSettings()
/// The card style the running overlay last reported. Declared beside the settings for the same
/// initialization-order reason.
nonisolated(unsafe) var reportedCardStyle = OverlayCardStyle.previews

/// The rectangle the overlay actually occupies, which stops short of the menu bar and any camera
/// housing. Every card coordinate below is measured in it and then translated back to the screen,
/// because aiming at the display instead would miss by the reserved strip.
let overlayBounds = OverlayDisplayResolver.overlayBounds(
    displayBounds: CGDisplayBounds(CGMainDisplayID()),
    topContentInset: NSScreen.screens
        .first { $0.displayID == CGMainDisplayID() }?
        .overlayTopContentInset ?? 0
)

/// The card metrics the running overlay is drawing at, which depend on both the stage-scale
/// setting and how many windows the display has to hold.
func drawnMetrics(cardAspects: [[CGFloat?]]) -> StageMetrics {
    StageConstants.drawnMetrics(
        stageScale: CGFloat(interactionSettings.appearance(for: reportedCardStyle).stageScale),
        contentAspects: cardAspects,
        containerSize: overlayBounds.size,
        cardSpacing: CGFloat(interactionSettings.previewCardSpacing),
        cardStyle: reportedCardStyle,
        badgeGrowth: CGFloat(interactionSettings.badgeGrowth),
        wrapsRows: interactionSettings.commandTabWrapsRows
    )
}

func stageCenter(
    spaceIndex: Int,
    cardAspects: [[CGFloat?]],
    activeSpaceIndex: Int,
    inactiveScale: CGFloat
) -> CGPoint? {
    guard cardAspects.indices.contains(spaceIndex),
          cardAspects.indices.contains(activeSpaceIndex)
    else { return nil }

    let metrics = drawnMetrics(cardAspects: cardAspects)
    let stageHeights = StageConstants.stageLayouts(
        forContentAspects: cardAspects,
        screenWidth: overlayBounds.width,
        metrics: metrics
    ).map(\.stageSize.height)
    guard let visualCenterY = StageConstants.stageCenterY(
        spaceIndex: spaceIndex,
        stageHeights: stageHeights,
        activeSpaceIndex: activeSpaceIndex,
        inactiveScale: inactiveScale,
        containerHeight: overlayBounds.height,
        stageScale: metrics.scaleFactor
    ) else { return nil }
    return CGPoint(
        x: overlayBounds.midX,
        y: overlayBounds.minY + visualCenterY
    )
}

/// Where a drop into `destinationSpaceIndex` lands once picking up the given card has switched
/// the overlay to its drag view, which draws every stage at one fitted scale (KHA-553).
func dragViewDropPoint(
    cardAspects: [[CGFloat?]],
    sourceSpaceIndex: Int,
    sourceWindowIndex: Int?,
    destinationSpaceIndex: Int
) -> CGPoint? {
    let reservesIndicator = ProcessInfo.processInfo.environment["DEBUT_FORCE_DISPLAY_STACK_INDICATOR"] == "1"
        || NSScreen.screens.count > 1
    return StageConstants.dragViewDropPoint(
        contentAspects: cardAspects,
        stageScale: CGFloat(interactionSettings.appearance(for: reportedCardStyle).stageScale),
        cardSpacing: CGFloat(interactionSettings.previewCardSpacing),
        containerSize: overlayBounds.size,
        reservesDisplayIndicator: reservesIndicator,
        sourceSpaceIndex: sourceSpaceIndex,
        sourceWindowIndex: sourceWindowIndex,
        destinationSpaceIndex: destinationSpaceIndex,
        offersNewDesktops: SpaceService().canManageDesktops,
        cardStyle: reportedCardStyle,
        badgeGrowth: CGFloat(interactionSettings.badgeGrowth),
        wrapsRows: interactionSettings.commandTabWrapsRows
    ).map { CGPoint(x: overlayBounds.minX + $0.x, y: overlayBounds.minY + $0.y) }
}

func windowCenter(
    spaceIndex: Int,
    windowIndex: Int,
    cardAspects: [[CGFloat?]],
    activeSpaceIndex: Int,
    inactiveScale: CGFloat
) -> CGPoint? {
    // Window hit testing is expressed in the overlay window's screen space,
    // unlike drag destinations, which use the named SwiftUI coordinate space.
    StageConstants.windowCardCenter(
        spaceIndex: spaceIndex,
        windowIndex: windowIndex,
        contentAspects: cardAspects,
        activeSpaceIndex: activeSpaceIndex,
        inactiveScale: inactiveScale,
        containerSize: overlayBounds.size,
        metrics: drawnMetrics(cardAspects: cardAspects)
    ).map(onScreen)
}

func stageCenter(
    spaceIndex: Int,
    cardAspects: [[CGFloat?]],
    activeSpaceIndex: Int,
    focusedSpaceIndex: Int,
    inactiveScale: CGFloat
) -> CGPoint? {
    guard let centered = stageCenter(
        spaceIndex: spaceIndex,
        cardAspects: cardAspects,
        activeSpaceIndex: focusedSpaceIndex,
        inactiveScale: inactiveScale
    ), let offset = focusedStackOffset(
        cardAspects: cardAspects,
        activeSpaceIndex: activeSpaceIndex,
        focusedSpaceIndex: focusedSpaceIndex,
        inactiveScale: inactiveScale
    ) else { return nil }
    return CGPoint(x: centered.x, y: centered.y + offset)
}

/// The focused stack remains anchored to its baseline slot. A second drag must use that rendered
/// position, not merely the focused layout's centered position.
func focusedStackOffset(
    cardAspects: [[CGFloat?]],
    activeSpaceIndex: Int,
    focusedSpaceIndex: Int,
    inactiveScale: CGFloat
) -> CGFloat? {
    guard cardAspects.indices.contains(activeSpaceIndex),
          cardAspects.indices.contains(focusedSpaceIndex)
    else { return nil }

    let metrics = drawnMetrics(cardAspects: cardAspects)
    return StageConstants.focusedStackTranslation(
        contentAspects: cardAspects,
        screenWidth: overlayBounds.width,
        activeSpaceIndex: activeSpaceIndex,
        focusedSpaceIndex: focusedSpaceIndex,
        inactiveScale: inactiveScale,
        containerHeight: overlayBounds.height,
        metrics: metrics
    )
}

// A stage resting at the bottom of the stack can put a card's centre below the overlay, and a
// drag started there grabs nothing.
func visiblePickupPoint(cardCenter: CGPoint, cardHeight: CGFloat) -> CGPoint {
    let top = max(cardCenter.y - cardHeight / 2, overlayBounds.minY)
    let bottom = min(cardCenter.y + cardHeight / 2, overlayBounds.maxY)
    guard bottom > top else { return cardCenter }
    return CGPoint(x: cardCenter.x, y: (top + bottom) / 2)
}

/// Lifts a point from the overlay's own coordinate space into the screen's.
func onScreen(_ pointInOverlay: CGPoint) -> CGPoint {
    CGPoint(
        x: overlayBounds.minX + pointInOverlay.x,
        y: overlayBounds.minY + pointInOverlay.y
    )
}

/// The active space's own card shapes, on their own. The stack collapses to one stage here
/// because the caller only wants a point within it, not where it sits in the stack.
func activeSpaceCardAspects(in state: [String: String]) -> [CGFloat?] {
    let aspects = spaceCardAspects(in: state)
    guard let index = Int(state["activeSpaceIndex"] ?? ""), aspects.indices.contains(index)
    else { return [] }
    return aspects[index]
}

func firstWindowCenter(in state: [String: String]) -> CGPoint? {
    let aspects = activeSpaceCardAspects(in: state)
    guard !aspects.isEmpty else { return nil }

    return StageConstants.windowCardCenter(
        spaceIndex: 0,
        windowIndex: 0,
        contentAspects: [aspects],
        activeSpaceIndex: 0,
        inactiveScale: 1,
        containerSize: overlayBounds.size,
        metrics: drawnMetrics(cardAspects: [aspects])
    ).map(onScreen)
}

final class LockedApplicationResult: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?

    func store(_ application: NSRunningApplication?) {
        lock.lock()
        self.application = application
        lock.unlock()
    }

    func load() -> NSRunningApplication? {
        lock.lock()
        defer { lock.unlock() }
        return application
    }
}

let debutBundleID = "com.thomplth.Debut"

/// LaunchServices answers a bundle-ID lookup with a single bundle even when several claim the
/// identifier, and its choice between them is neither stable nor reported. A stale probe app
/// declaring `com.thomplth.Debut` was handed to two consecutive runs, launched, crashed within a
/// second, and the missing `app_ready` read as Debut failing to start — with nothing in the log
/// naming the bundle that actually ran. Ambiguity is therefore refused rather than resolved.
func debutApplicationURL() -> URL {
    let claimants = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: debutBundleID)
    guard let url = claimants.first else {
        fail("No application claims the bundle identifier \(debutBundleID)")
        exit(1)
    }
    guard claimants.count == 1 else {
        fail("\(claimants.count) applications claim the bundle identifier \(debutBundleID)")
        for claimant in claimants { info("  \(claimant.path)") }
        info("  Remove the ones that are not Debut; LaunchServices picks between them at random.")
        exit(1)
    }
    return url
}

func launchDebut(arguments: [String] = []) -> NSRunningApplication? {
    let url = debutApplicationURL()
    if isRemoteCI {
        guard let executable = Bundle(url: url)?.executableURL else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            info("Launching \(executable.path) failed: \(error)")
            return nil
        }
        var application: NSRunningApplication?
        let launched = waitFor(timeout: 10) {
            application = NSRunningApplication(processIdentifier: process.processIdentifier)
            return application?.isFinishedLaunching == true || !process.isRunning
        }
        guard launched, process.isRunning else {
            info("Debut did not finish launching, pid=\(process.processIdentifier) running=\(process.isRunning)")
            return nil
        }
        return application
    }
    let semaphore = DispatchSemaphore(value: 0)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = arguments
    configuration.createsNewApplicationInstance = true
    let result = LockedApplicationResult()
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { application, _ in
        result.store(application)
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 10)
    return result.load()
}

/// Whether the window server is showing an overlay-sized Debut window right now. The diagnostic
/// state block reports that Debut opened a session, never that the window arrived: an overlay the
/// window server refuses a Space leaves `overlayVisible` true with nothing on screen.
func overlayWindowIsOnScreen() -> Bool {
    let debutPIDs = Set(
        NSRunningApplication
            .runningApplications(withBundleIdentifier: debutBundleID)
            .map(\.processIdentifier)
    )
    guard !debutPIDs.isEmpty,
          let listing = CGWindowListCopyWindowInfo(
              [.optionOnScreenOnly, .excludeDesktopElements],
              kCGNullWindowID
          ) as? [[String: Any]]
    else { return false }

    let display = CGDisplayBounds(CGMainDisplayID())
    return listing.contains { window in
        guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              debutPIDs.contains(pid),
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              let width = bounds["Width"], let height = bounds["Height"]
        else { return false }
        return width * height > display.width * display.height / 2
    }
}

func visibleWindowTitles(for processIdentifier: pid_t) -> [String] {
    guard let rawWindows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[String: Any]] else { return [] }

    return rawWindows.compactMap { window in
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processIdentifier else {
            return nil
        }
        return window[kCGWindowName as String] as? String
    }
}

/// The strings Debut has *drawn*, which is what every caller here asserts on. A menu bar is
/// deliberately not walked: it is not a window, and once Debut runs as a regular application the
/// Apple menu hangs Recent Items off it — a list naming the very fixture files these checks count,
/// realized lazily by the walk itself, so a card leaving the overlay need not lower its count.
func accessibilityStrings(for processIdentifier: pid_t) -> [String] {
    let application = AXUIElementCreateApplication(processIdentifier)
    var strings: [String] = []
    var visited = Set<CFHashCode>()

    func visit(_ element: AXUIElement) {
        let hash = CFHash(element)
        guard visited.insert(hash).inserted else { return }

        var roleValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success,
           let role = roleValue as? String,
           role == kAXMenuBarRole || role == "AXExtrasMenuBar" {
            return
        }

        for attribute in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            var rawValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &rawValue
            ) == .success,
                let value = rawValue as? String,
                !value.isEmpty
            else { continue }
            strings.append(value)
        }

        var rawChildren: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXChildrenAttribute as CFString,
            &rawChildren
        ) == .success,
            let children = rawChildren as? [AXUIElement]
        else { return }
        children.forEach(visit)
    }

    visit(application)
    return strings
}

func focusedWindowElement(for processIdentifier: pid_t) -> AXUIElement? {
    let application = AXUIElementCreateApplication(processIdentifier)
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
        application,
        kAXFocusedWindowAttribute as CFString,
        &focused
    ) == .success, let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID()
    else { return nil }
    return (element as! AXUIElement)
}

/// Read the live keyboard owner so cached application state cannot pass a failed switch.
///
/// This is the window the focused app names, not proof that typed keys reach it: an app names its
/// remembered window before that window is key, and no AX attribute reports key status reliably
/// (window AXFocused stayed false for TextEdit's key windows in the Tart guest). A check that
/// needs keyboard delivery types into a fixture instead, as `scenario_click_to_key_switch` does.
func liveKeyboardFocus() -> (ownerPID: pid_t, windowID: CGWindowID)? {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.05)
    var applicationRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString,
                                        &applicationRef) == .success,
          let applicationRef, CFGetTypeID(applicationRef) == AXUIElementGetTypeID() else { return nil }
    let application = applicationRef as! AXUIElement
    AXUIElementSetMessagingTimeout(application, 0.05)
    var ownerPID: pid_t = 0
    var windowRef: CFTypeRef?
    guard AXUIElementGetPid(application, &ownerPID) == .success,
          AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString,
                                         &windowRef) == .success,
          let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else { return nil }
    let window = windowRef as! AXUIElement
    AXUIElementSetMessagingTimeout(window, 0.05)
    guard let windowID = windowIdentifier(of: window) else { return nil }
    return (ownerPID, windowID)
}

func windowSize(_ window: AXUIElement) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
    return size
}

/// Requests a size and reports the one the window settled on. An app clamps either axis to its
/// own limits — TextEdit held a 945pt width against a 1100pt request while taking the height —
/// so the settled size is the fixture and the requested size is only an intent.
func resizeWindow(_ window: AXUIElement, to size: CGSize, from before: CGSize) -> CGSize? {
    for _ in 0..<3 {
        var requested = size
        guard let value = AXValueCreate(.cgSize, &requested) else { return nil }
        let result = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        if result == .success, waitFor(timeout: 2, { windowSize(window) != before }) {
            break
        }
        wait(0.25)
    }
    return windowSize(window)
}

func windowIsFullscreen(_ window: AXUIElement) -> Bool {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success
    else { return false }
    return (value as? Bool) == true
}

/// Returns whether the Space transition actually completed, since a virtualized guest can
/// accept the attribute and never animate.
@discardableResult
func setWindowFullscreen(_ window: AXUIElement, _ enabled: Bool, timeout: TimeInterval = 10) -> Bool {
    AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, enabled as CFBoolean)
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if windowIsFullscreen(window) == enabled { return true }
        wait(0.25)
    } while Date() < deadline
    return false
}

/// A desktop transition is a composited animation the Dock drives, so nothing about it is ready
/// on the next line; polling the window server is the signal, not a sleep long enough to hope.
func waitFor(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        wait(0.1)
    } while Date() < deadline
    return false
}

func waitForSpaceCount(_ expected: Int, timeout: TimeInterval = 5) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if Int(readState()["spaceCount"] ?? "") == expected { return true }
        wait(0.1)
    } while Date() < deadline
    return false
}

func toggleSystemWindowOverview(mode: Int) {
    if isRemoteCI, mode == 0 {
        let wasActive = systemWindowOverviewActive()
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        _ = waitFor { systemWindowOverviewActive() != wasActive }
        return
    }
    let process = Process()
    process.executableURL = URL(
        fileURLWithPath: "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control"
    )
    process.arguments = ["\(mode)"]
    try? process.run()
    process.waitUntilExit()
    wait(1.5)
}

/// Closes a system overview whatever state it reached. Mission Control can open well after its
/// launcher returns when a desktop transition is still settling, so an Escape posted on schedule
/// can land before it exists; the overview then stays up and every later check reads it as the
/// user's. Escape first, then the launcher's own toggle, and report whether it actually went.
func dismissSystemWindowOverview(
    isActive: @escaping () -> Bool = systemWindowOverviewActive,
    pressEscape: () -> Void = {
        postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [])
        postKeyUp(keyCode: CGKeyCode(kVK_Escape), flags: [])
    },
    toggle: () -> Void = { toggleSystemWindowOverview(mode: 0) },
    waitUntil: (() -> Bool) -> Bool = { waitFor($0) }
) -> Bool {
    if !isActive() { return true }
    pressEscape()
    if waitUntil({ !isActive() }) { return true }
    toggle()
    return waitUntil { !isActive() }
}

/// Whether Mission Control, App Exposé or Show Desktop is up, read the way Debut reads it, so
/// the harness and the product cannot disagree about a release's overview markers. This
/// process never learns to trust the Dock's backdrop (KHA-1137), so on macOS 27 only
/// WindowManager's overlay counts here.
func systemWindowOverviewActive() -> Bool {
    DockOverviewDetector.isActive()
}

/// Whether the Dock's display-sized layer-20 backdrop is on screen with no overview open and
/// an ordinary desktop showing: the state in which Debut never learns to trust it.
func dockBackdropStaysOnDesktop() -> Bool {
    guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27,
          !systemWindowOverviewActive(),
          SpaceService().currentDesktopIndex() != nil
    else { return false }
    return dockBackdropOnScreen()
}

func dockBackdropOnScreen() -> Bool {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains { window in
        (window[kCGWindowOwnerName as String] as? String) == "Dock"
            && (window[kCGWindowLayer as String] as? NSNumber)?.int32Value == 20
            && DockOverviewDetector.isDisplaySized(window, displayBounds: DockOverviewDetector.activeDisplayBounds())
    }
}

/// The on-screen Dock and WindowManager windows the overview detector weighs, for a failure log.
func systemOverviewMarkers() -> [String] {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.compactMap { window in
        guard let owner = window[kCGWindowOwnerName as String] as? String,
              ["Dock", "WindowManager"].contains(owner),
              let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue, (18...20).contains(layer),
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
        else { return nil }
        let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? -1
        return "\(owner) layer \(layer) \(Int(rect.width))×\(Int(rect.height)) at \(Int(rect.minX)),\(Int(rect.minY)) alpha \(alpha)"
    }
}

func wait(_ seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    // App lifecycle/activation caches receive main-run-loop notifications. Sleeping this
    // thread left stale app instances after the duration matrix's repeated relaunches.
    while Date() < deadline {
        if !RunLoop.current.run(mode: .default, before: deadline) {
            Thread.sleep(forTimeInterval: max(0, deadline.timeIntervalSinceNow))
        }
    }
}

@discardableResult
func terminateDebutAndWait(timeout: TimeInterval = 10) -> Bool {
    for application in NSRunningApplication.runningApplications(
        withBundleIdentifier: debutBundleID
    ) {
        _ = application.terminate()
    }

    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if NSRunningApplication.runningApplications(
            withBundleIdentifier: debutBundleID
        ).isEmpty {
            return true
        }
        wait(0.1)
    } while Date() < deadline
    return false
}

func waitForDebutReady(
    _ application: NSRunningApplication?,
    timeout: TimeInterval = 10
) -> Bool {
    guard let application else { return false }
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if !application.isTerminated,
           readEvents().contains(where: { $0["event"] == "app_ready" }) {
            return true
        }
        wait(0.1)
    } while Date() < deadline
    return false
}

func clearDiagnosticFile() {
    try? FileManager.default.removeItem(at: diagnosticFile)
}

// A forced first launch resumes saved setup progress, so a journey that stopped on a later page
// leaves the next run starting there, missing Welcome, and failing to the same page again (KHA-935).
func clearOnboardingProgress() {
    let defaults = UserDefaults(suiteName: debutBundleID)
    for key in ["setupCheckpoint", "onboardingCheckpoint", "tutorialCheckpoint", "setupPermissionReturn"] {
        defaults?.removeObject(forKey: key)
    }
}

// A warm, reused guest keeps whatever desktop the previous run left active. Fixture windows
// open on the active desktop, so without this a run that ended on a later desktop plants the
// next run's fixtures with no empty desktop after them — the exact adjacency every drop/move
// check needs. Debut is the only thing in this environment proven to move the real desktop
// (it forges the DockSwipe gesture itself); the OS's own Control-Left shortcut is not — so this
// launches a throwaway instance solely to drive the switch, then quits before the real fixtures
// are created.
//
// This must run after every supporting global above (diagnosticFile in particular) has been
// initialized: main.swift runs top-level `let`s in sequential order, not lazily, and
// Permission-negative onboarding checks are dispatched only by the disposable guest runner.
// A focused guest-only replay for setup persistence, after a full VM validation run.
if CommandLine.arguments.dropFirst().first == "onboarding-speed-check" {
    _ = terminateDebutAndWait()
    clearOnboardingProgress()
    clearDiagnosticFile()
    onboardingApplication = launchDebut(arguments: ["--show-onboarding"])
    let ready = waitForDebutReady(onboardingApplication)
    let passed = ready && onboardingPress("Get started") && onboardingPress("Continue")
        && onboardingPress("Continue") && verifySetupDurationPersistence()
    _ = takeScreenshot("onboarding_speed_persistence")
    _ = terminateDebutAndWait()
    print("Onboarding speed persistence: \(passed ? "PASS" : "FAIL")")
    exit(passed ? 0 : 1)
}

if CommandLine.arguments.dropFirst().first == "onboarding-permission-check" {
    // A stale grant, listed but for another signature, leaves Accessibility as untrusted as a denial.
    let staleGrant = CommandLine.arguments.last == "stale"
    let deniedAccessibility = CommandLine.arguments.last == "accessibility" || staleGrant
    let oneDesktop = CommandLine.arguments.last == "desktop"
    clearOnboardingProgress()
    clearDiagnosticFile()
    onboardingApplication = launchDebut(arguments: ["--show-onboarding"])
    let runtimeReady = deniedAccessibility || waitFor(timeout: 15) {
        readState()["eventTapRunning"] == "true"
            && (Int(readState()["windowsInActiveSpace"] ?? "0") ?? 0) > 0
    }
    if !runtimeReady { info("  Onboarding fixture never became ready for shortcut input") }
    let appeared = waitFor(timeout: 10) { onboardingButton("Get started") != nil }
    var passed = runtimeReady && appeared
    if deniedAccessibility {
        passed = passed && onboardingContains("Required") && !onboardingGetStartedEnabled()
        _ = takeScreenshot(staleGrant ? "onboarding_stale_grant" : "onboarding_accessibility_denied")
    } else {
        passed = passed && onboardingPress("Get started") && onboardingContinueEnabled()
        if oneDesktop {
            passed = passed && SpaceService().userDesktops().count == 1
                && !onboardingContains("Unlock more with multiple desktops")
            _ = takeScreenshot("onboarding_one_desktop")
        }
        passed = passed && currentOnboardingTarget() == nil
            && onboardingPress("Continue") && onboardingContinueEnabled()
            && onboardingPress("Continue") && onboardingContains("Enable faster desktop switching")
            && onboardingPress("Continue") && onboardingContains("You’re ready")
            && onboardingPress("Start using Debut")
        if oneDesktop { passed = passed && SpaceService().userDesktops().count == 1 }
        _ = takeScreenshot("onboarding_without_capture_complete")
    }
    _ = terminateDebutAndWait()
    let journey = oneDesktop ? "one-desktop" : deniedAccessibility ? "denied-accessibility" : "denied-capture"
    print("Onboarding \(journey) flow: \(passed ? "PASS" : "FAIL")")
    // The journeys are the permissions group; record them like any other check.
    currentGroup = "permissions"
    currentScenario = "onboarding-\(journey)"
    recordCheck("First-use onboarding completes with \(journey)", status: passed ? "passed" : "failed")
    exit(passed ? 0 : 1)
}

// waitForDebutReady() reads diagnosticFile through readEvents() — dispatching this subcommand
// any earlier in the file reads that global before its initializer runs and segfaults.
if CommandLine.arguments.dropFirst().first == "switch-to-desktop" {
    let target = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 0
    clearDiagnosticFile()
    let service = SpaceService()
    let application = launchDebut()
    // A newly started AX server can consume its 10-second response timeout on a cold guest.
    let ready = waitForDebutReady(application, timeout: 20)
    var landed = false
    if ready {
        postQuickSwitch(to: target)
        landed = waitFor { service.currentDesktopIndex() == target }
        wait(0.5)
    }
    _ = terminateDebutAndWait()
    print("switch-to-desktop \(target): ready=\(ready) landed=\(landed) "
        + "index=\(service.currentDesktopIndex().map(String.init) ?? "unknown")")
    exit(landed ? 0 : 1)
}

// Read-only audit of AX vs Core Graphics vs SkyLight window enumeration. Launches nothing
// and mutates nothing, so it can sample a session Debut is already running in.
if CommandLine.arguments.dropFirst().first == "window-audit" {
    let arguments = Array(CommandLine.arguments.dropFirst(2))
    WindowAudit.run(
        samples: Int(arguments.first ?? "") ?? 1,
        interval: Double(arguments.dropFirst().first ?? "") ?? 1.0,
        bundleFilter: arguments.dropFirst(2).first
    )
    exit(0)
}

// Walks every desktop and audits from each, so that every window is sampled at least once
// while its own desktop is the showing one. AX enumerability depends on which desktop is
// showing, so a single-desktop audit cannot tell an AX-invisible window apart from a
// genuinely auxiliary one. Drives the running Debut's quick-switch chord rather than
// launching its own instance, so the session under test is the one being measured.
//
// Unlike `window-audit` this takes over the foreground session: it switches the user's
// desktops. Run it only when the user has asked for it, never as part of a suite.
if CommandLine.arguments.dropFirst().first == "window-audit-desktops" {
    let service = SpaceService()
    let origin = service.currentDesktopIndex() ?? 0
    let count = service.desktopCount()
    print("AUDITWALK desktops=\(count) origin=\(origin)")
    for desktop in 0..<count {
        postQuickSwitch(to: desktop)
        let landed = waitFor { service.currentDesktopIndex() == desktop }
        wait(1.0)
        print("AUDITDESKTOP \(desktop) landed=\(landed)")
        WindowAudit.run(samples: 1, interval: 0, bundleFilter: nil)
    }
    postQuickSwitch(to: origin)
    _ = waitFor { service.currentDesktopIndex() == origin }
    exit(0)
}

/// Receives the permission guide's drag the way any file drop target does, so the check sees
/// exactly what System Settings is handed.
final class GuideDropTarget: NSView {
    var received: [URL] = []
    var offeredTypes: [String] = []
    var offeredOperations: NSDragOperation = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .URL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        offeredTypes = sender.draggingPasteboard.types?.map(\.rawValue) ?? []
        offeredOperations = sender.draggingSourceOperationMask
        return [.copy, .link, .generic].first { offeredOperations.contains($0) } ?? []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        received = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return !received.isEmpty
    }
}

/// Bundles SwiftUI's drag machinery copied into the user's caches, one folder per drag.
func swiftUIDragCopies() -> Set<String> {
    let caches = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
    let folders = (try? FileManager.default.contentsOfDirectory(atPath: caches.path)) ?? []
    return Set(folders.filter { $0.hasPrefix("com.apple.SwiftUI.Drag-") }.flatMap { folder in
        ((try? FileManager.default.contentsOfDirectory(atPath: caches.appendingPathComponent(folder).path)) ?? [])
            .map { "\(folder)/\($0)" }
    })
}

/// Posts a left-button drag from a background thread, so the main thread stays free to answer
/// the drop as a destination while the drag is in flight.
func postBackgroundDrag(from start: CGPoint, to end: CGPoint, done: @escaping @Sendable () -> Void) {
    Thread.detachNewThread {
        func post(_ type: CGEventType, _ point: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        post(.leftMouseDown, start)
        Thread.sleep(forTimeInterval: 0.25)
        for step in 1...24 {
            let progress = CGFloat(step) / 24
            post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * progress,
                                            y: start.y + (end.y - start.y) * progress))
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.3)
        post(.leftMouseUp, end)
        done()
    }
}

/// The guide's drag tile, from the window server: the guide is Debut's only floating-level
/// window, and the tile spans its vertical middle (59-111pt of 154). Its label is not reachable
/// through AX, which skips the borderless nonactivating panel.
@MainActor
func permissionGuideDragTileFrame() -> CGRect? {
    guard let pid = onboardingApplication?.processIdentifier,
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    for window in windows {
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              (window[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.floatingWindow)),
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds),
              frame.height > 100, frame.height < 200 else { continue }
        return CGRect(x: frame.minX + 15, y: frame.minY + 59, width: frame.width - 30, height: 52)
    }
    return nil
}

// KHA-1074: the drop must receive the installed Debut.app. SwiftUI's onDrag handed it a copy of the
// whole bundle in ~/Library/Caches/com.apple.SwiftUI.Drag-<UUID>, which System Settings then
// listed and LaunchServices registered as a second Debut.
if CommandLine.arguments.dropFirst().first == "onboarding-guide-drag-check" {
    currentGroup = "permissions"
    currentScenario = "onboarding-guide-drag"
    let installed = debutApplicationURL().resolvingSymlinksInPath()
    let copiesBefore = swiftUIDragCopies()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    NSApp.finishLaunching()

    clearOnboardingProgress()
    clearDiagnosticFile()
    onboardingApplication = launchDebut(arguments: ["--show-onboarding"])
    let pressed = waitFor(timeout: 10) { onboardingButton("Allow Accessibility") != nil }
        && onboardingPress("Allow Accessibility")
    var tileFrame: CGRect?
    _ = waitFor(timeout: 15) {
        tileFrame = permissionGuideDragTileFrame()
        return tileFrame.map { $0.width > 0 && $0.height > 0 } ?? false
    }

    let visible = (NSScreen.screens.first { $0.displayID == CGMainDisplayID() } ?? NSScreen.main)?.visibleFrame
        ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
    let primaryHeight = NSScreen.screens.first?.frame.height ?? visible.maxY
    let dropFrame = CGRect(x: visible.minX + 40, y: visible.maxY - 260, width: 240, height: 220)
    let dropWindow = NSWindow(contentRect: dropFrame, styleMask: .borderless, backing: .buffered, defer: false)
    let target = GuideDropTarget(frame: CGRect(origin: .zero, size: dropFrame.size))
    dropWindow.contentView = target
    dropWindow.level = .floating
    dropWindow.backgroundColor = .systemTeal
    dropWindow.isReleasedWhenClosed = false
    dropWindow.orderFrontRegardless()
    // Global CG coordinates put the origin at the primary display's top-left.
    let dropPoint = CGPoint(x: dropFrame.midX, y: primaryHeight - dropFrame.midY)

    var dragFinished = false
    if let tileFrame, pressed {
        let start = CGPoint(x: tileFrame.minX + 30, y: tileFrame.midY)
        let finished = LockedFlag()
        postBackgroundDrag(from: start, to: dropPoint) { finished.set() }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !(finished.value && !target.received.isEmpty) {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05),
                                           inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            if finished.value, target.received.isEmpty, deadline.timeIntervalSinceNow < 10 { break }
        }
        dragFinished = finished.value
    }
    let newCopies = swiftUIDragCopies().subtracting(copiesBefore).sorted()
    let receivedPaths = target.received.map { $0.resolvingSymlinksInPath().path }
    info("  Allow Accessibility pressed: \(pressed); guide tile frame: \(tileFrame.map { "\($0)" } ?? "none")")
    info("  Drop target \(dropFrame) at CG \(dropPoint); drag finished: \(dragFinished)")
    info("  Offered types: \(target.offeredTypes); operations: \(target.offeredOperations.rawValue)")
    info("  Installed app: \(installed.path); received: \(receivedPaths)")
    info("  New SwiftUI drag copies: \(newCopies)")
    _ = takeScreenshot("onboarding_guide_drag")
    dropWindow.close()
    _ = terminateDebutAndWait()

    let passed = pressed && tileFrame != nil && receivedPaths == [installed.path] && newCopies.isEmpty
    print("Permission guide drag: \(passed ? "PASS" : "FAIL")")
    recordCheck("The permission guide drags the installed Debut, not a copy", status: passed ? "passed" : "failed")
    exit(passed ? 0 : 1)
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

// MARK: - Main

header("Debut E2E — Screen Interaction Tests")

// Resolved before the running check, because a second bundle claiming the identifier can also be
// the process already running under it, which would read as "Debut running" and test nothing.
let debutURL = debutApplicationURL()

let running = NSRunningApplication.runningApplications(withBundleIdentifier: debutBundleID)
if running.isEmpty {
    info("Launching Debut...")
    guard waitForDebutReady(launchDebut()) else {
        fail("Debut did not start at \(debutURL.path)")
        exit(1)
    }
} else {
    info("Debut running (PID \(running[0].processIdentifier))")
}
wait(1)

// A prior interrupted run can leave the event-tap session or overlay active.
// Normalize both before the baseline so the first activation is deterministic.
postKeyDown(keyCode: CGKeyCode(kVK_Escape))
postKeyUp(keyCode: CGKeyCode(kVK_Escape))
postFlagsChanged(flags: [])
wait(0.5)

@MainActor
func scenario_baseline() {
    // --- 1. Baseline ---
    header("1. Baseline")
    _ = takeScreenshot("00_baseline")

    test("App is reachable via diagnostics") {
        let state = readState()
        info("  State: \(state)")
        return state["spaceCount"] != nil
    }

    test("Event tap is running") {
        return readState()["eventTapRunning"] == "true"
    }

    test("Windows discovered") {
        let windowCount = readState()["windowsInActiveSpace"] ?? "0"
        let events = readEvents()
        let reconciled = events.contains(where: { $0["event"] == "windows_reconciled" || $0["event"] == "windows_discovered" })
        info("  Windows in active space: \(windowCount), reconciled: \(reconciled)")
        return (Int(windowCount) ?? 0) > 0
    }

    // --- 1b. Spaces track the desktops macOS has ---
    // This replaced a section asserting that Debut painted its own full-screen desktop surface.
    // Spaces are real desktops now, so macOS draws the desktop and the only thing left to hold
    // honest is that Debut's space list agrees with the window server's desktop list.
    header("1b. Spaces match the desktop list")
    let userDesktopCount = SpaceService().userDesktops().count
    info("  User desktops: \(userDesktopCount)")

    test("A space exists for every desktop and no others") {
        userDesktopCount > 0 && waitForSpaceCount(userDesktopCount)
    }
}

@MainActor
func scenario_system_overviews() {
    let userDesktopCount = SpaceService().userDesktops().count
    // --- 1c. System window overviews ---
    // Mission Control and App Exposé can change the Space behind Debut's back. Debut must follow
    // a desktop it did not switch to, and must not invent or drop a space on the way through.
    header("1c. Mission Control and App Exposé")

    info("Opening Mission Control with Control-Up...")
    toggleSystemWindowOverview(mode: 0)
    _ = takeScreenshot("00_mission_control")
    toggleSystemWindowOverview(mode: 0)
    if !dismissSystemWindowOverview() { info("  Mission Control was still open after its second toggle") }

    test("The space list survives Mission Control") {
        waitForSpaceCount(userDesktopCount)
    }

    test("The active space still points at a real desktop after Mission Control") {
        let index = Int(readState()["activeSpaceIndex"] ?? "") ?? -1
        return index >= 0 && index < userDesktopCount
    }

    info("Opening App Exposé with Control-Down...")
    toggleSystemWindowOverview(mode: 2)
    _ = takeScreenshot("00_app_expose")
    toggleSystemWindowOverview(mode: 2)
    if !dismissSystemWindowOverview(toggle: { toggleSystemWindowOverview(mode: 2) }) {
        info("  App Exposé was still open after its second toggle")
    }

    test("The space list survives App Exposé") {
        waitForSpaceCount(userDesktopCount)
    }
}

@MainActor
func scenario_space_switch() {
    let userDesktopCount = SpaceService().userDesktops().count
    // --- 1d. A space switch moves the real desktop ---
    // This is what the architecture is for, and until desktops were provisioned there was no check
    // of it anywhere: a one-desktop host makes every SpaceSwitchPlan nil, so the switch path was
    // never entered. The quick-switch chord is used rather than the overlay because it is a global
    // immediate switch, so the assertion is about the desktop rather than about overlay timing.
    //
    // The window server is the authority here. Debut's own activeSpaceIndex agreeing with itself
    // proves nothing; it has to agree with the desktop macOS is actually showing.
    header("1d. A space switch changes the desktop macOS shows")

    let switchSpaceService = SpaceService()

    // Which desktop the host happens to be showing is not this suite's to decide — a reused VM
    // starts on whichever one the last run left. Switching is therefore expressed as "away from
    // here and back", not as a jump to a hardcoded desktop 2.
    if userDesktopCount < 2 {
        skipTest("Quick-switching to another space moves macOS to that space's desktop",
                 reason: "This host has one desktop, so there is nothing to switch to")
        skipTest("Debut's active space follows the desktop it switched to",
                 reason: "This host has one desktop, so there is nothing to switch to")
        skipTest("Quick-switching back returns to the original desktop",
                 reason: "This host has one desktop, so there is nothing to switch to")
        skipTest("The window server accepts a destination Space's front process being seeded",
                 reason: "This host has one desktop, so there is no destination Space to seed")
    } else if let startingDesktop = switchSpaceService.currentDesktopIndex() {
        let targetDesktop = startingDesktop == 0 ? 1 : 0
        info("  Switching from desktop \(startingDesktop) to \(targetDesktop)")

        // Whether the window server honours SLSSpaceSetFrontPSN cannot be established off-device:
        // it is resolved by dlsym and fails by returning an error, never by failing to build. The
        // seed runs here against the desktop the following switch reveals, which is the production
        // ordering, so a rejected write and a disrupted switch both surface in this section.
        let desktopIDs = switchSpaceService.userDesktops()
        let seedTargetDesktopID = desktopIDs.indices.contains(targetDesktop)
            ? desktopIDs[targetDesktop] : nil
        let seedPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.TextEdit")
            .first?.processIdentifier
        let seedAccepted = seedTargetDesktopID.flatMap { desktopID in
            seedPID.map { switchSpaceService.setFrontProcess(pid: $0, onDesktop: desktopID) }
        }
        info("  Front-process seed: pid=\(seedPID.map(String.init) ?? "none") "
            + "desktop=\(seedTargetDesktopID.map(String.init) ?? "none") "
            + "accepted=\(seedAccepted.map(String.init) ?? "not attempted")")

        test("The window server accepts a destination Space's front process being seeded") {
            seedAccepted == true
        }

        let switched = quickSwitch(to: targetDesktop, using: switchSpaceService)
        let _ = takeScreenshot("00_space_switch_desktop_2")

        test("Quick-switching to another space moves macOS to that space's desktop") {
            switched
        }

        test("Debut's active space follows the desktop it switched to") {
            waitFor { Int(readState()["activeSpaceIndex"] ?? "") == targetDesktop }
        }

        let returned = quickSwitch(to: startingDesktop, using: switchSpaceService)

        test("Quick-switching back returns to the original desktop") {
            returned && waitFor { Int(readState()["activeSpaceIndex"] ?? "") == startingDesktop }
        }

        // Dock progress saturates at one desktop per gesture. Instant mode posts the complete
        // adjacent-gesture route as one batch so Dock does not settle between its endpoints.
        if userDesktopCount >= 3 {
            let atFirst = quickSwitch(to: 0, using: switchSpaceService)
            let jumped = quickSwitch(to: 2, using: switchSpaceService)
            let farEndpointScreenshot = takeScreenshot("00_space_switch_far_endpoint")
            info("  Two-desktop jump from 0: reached first desktop \(atFirst), landed on "
                + "\(switchSpaceService.currentDesktopIndex().map(String.init) ?? "none")")

            test("A jump across two desktops lands on the far desktop") {
                atFirst && jumped
            }

            if userDesktopCount >= 4 {
                let resetForThreeHop = quickSwitch(to: 0, using: switchSpaceService)
                let threeHopJumped = quickSwitch(to: 3, using: switchSpaceService)

                test("A batched jump across three desktops lands on the far desktop") {
                    resetForThreeHop && threeHopJumped
                        && switchSpaceService.currentDesktopIndex() == 3
                }
            } else {
                skipTest("A batched jump across three desktops lands on the far desktop",
                         reason: "This host has fewer than four desktops")
            }

            let resetForBurst = quickSwitch(to: 0, using: switchSpaceService)
            postQuickSwitch(to: 1)
            postQuickSwitch(to: 2)
            let burstLanded = waitFor { switchSpaceService.currentDesktopIndex() == 2 }
            wait(0.5)
            let burstEndpointScreenshot = takeScreenshot("00_space_switch_burst_endpoint")
            let display = CGDisplayBounds(CGMainDisplayID())
            let burstEndpointDifference = changedPixelRatio(
                from: farEndpointScreenshot,
                to: burstEndpointScreenshot,
                centeredAt: CGPoint(x: display.midX, y: display.midY),
                cropSizeInPoints: CGSize(width: display.width * 0.7, height: display.height * 0.7)
            )
            info(
                "  Settled far-target vs burst-target changed pixel ratio: "
                    + "\(burstEndpointDifference.map { String(format: "%.4f", $0) } ?? "none")"
            )

            test("Rapid direct targets coalesce without overshooting the last desktop") {
                resetForBurst && burstLanded && switchSpaceService.currentDesktopIndex() == 2
            }

            test("A rapid switch settles at the same visual endpoint as a normal switch") {
                guard let burstEndpointDifference else { return false }
                return burstEndpointDifference < 0.02
            }

            let resetForReversal = quickSwitch(to: 0, using: switchSpaceService)
            postQuickSwitch(to: 2)
            let outboundHopObserved = waitFor(timeout: 5) {
                switchSpaceService.currentDesktopIndex().map { $0 != 0 } ?? false
            }
            postQuickSwitch(to: 0)
            let reversed = waitFor(timeout: 5) {
                switchSpaceService.currentDesktopIndex() == 0
                    && Int(readState()["activeSpaceIndex"] ?? "") == 0
            }

            test("A rapid target reversal returns from the already-posted hop") {
                resetForReversal && outboundHopObserved && reversed
            }
        } else {
            skipTest("A jump across two desktops lands on the far desktop",
                     reason: "This host has fewer than three desktops, so there is no two-hop jump")
            skipTest("A batched jump across three desktops lands on the far desktop",
                     reason: "This host has fewer than four desktops, so there is no three-hop jump")
            skipTest("Rapid direct targets coalesce without overshooting the last desktop",
                     reason: "This host has fewer than three desktops, so there is no burst edge")
            skipTest("A rapid switch settles at the same visual endpoint as a normal switch",
                     reason: "This host has fewer than three desktops, so there is no burst edge")
            skipTest("A rapid target reversal returns from the already-posted hop",
                     reason: "This host has fewer than three desktops, so there is no far reversal")
        }

        // Every later section needs window cards to select, hover and move, so this parts on the space
        // that actually holds the fixture windows rather than on desktop 0. Provisioning puts them on
        // whichever desktop was showing when the fixtures launched, which is not reliably the first —
        // parting on desktop 0 stranded the run on an empty space and sent Tab navigation red.
        if let populated = spaceWindowCounts(in: readState()).firstIndex(where: { $0 > 0 }) {
            let normalized = quickSwitch(to: populated, using: switchSpaceService)
            info("  Parting on space \(populated), which holds the fixture windows: \(normalized)")
        }
    } else {
        // A fullscreen Space is showing, so there is no user desktop index to switch away from.
        let reason = "No user desktop is showing, so there is no starting point to switch from"
        skipTest("Quick-switching to another space moves macOS to that space's desktop", reason: reason)
        skipTest("Debut's active space follows the desktop it switched to", reason: reason)
        skipTest("Quick-switching back returns to the original desktop", reason: reason)
        skipTest("A jump across two desktops lands on the far desktop", reason: reason)
        skipTest("The window server accepts a destination Space's front process being seeded",
                 reason: reason)
    }
}

@MainActor
func scenario_overlay_keyboard() {
    // --- 2. Open overlay with Cmd+Tab ---
    header("2. Open Space Manager overlay (window mode)")
    info("Posting Cmd (flagsChanged)...")
    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)

    info("Posting Cmd+Tab (keyDown)...")
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(1.5)

    _ = takeScreenshot("01_overlay_open")

    test("Overlay is visible") {
        for _ in 0..<30 {
            if readState()["overlayVisible"] == "true" { return true }
            wait(0.1)
        }
        info("  overlayVisible = \(readState()["overlayVisible"] ?? "nil")")
        return false
    }

    // The control for the same check in scenario 11: on an ordinary desktop the overlay window has
    // always reached the screen, so a failure there is about the Space and not about the check.
    test("The overlay window is on screen") {
        for _ in 0..<30 {
            if overlayWindowIsOnScreen() { return true }
            wait(0.1)
        }
        return false
    }

    test("Window previews contain non-uniform captured pixels") {
        for _ in 0..<30 {
            if (Int(readState()["variedWindowPreviewCount"] ?? "0") ?? 0) > 0 {
                return true
            }
            wait(0.1)
        }
        info("  Preview state: \(readState())")
        return false
    }
    let selectedWindowIndexBeforeNext = readState()["selectedWindowIndex"]

    // --- 3. Navigate: Tab to next window ---
    header("3. Navigate windows with Tab")
    info("Pressing Tab (next window)...")
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.5)

    _ = takeScreenshot("02_after_tab")

    test("Selection moved") {
        for _ in 0..<10 {
            if readState()["selectedWindowIndex"] != selectedWindowIndexBeforeNext { return true }
            wait(0.1)
        }
        let idx = readState()["selectedWindowIndex"] ?? "nil"
        info("  selectedWindowIndex stayed at \(idx)")
        return false
    }
    let selectedWindowIndexAfterNext = readState()["selectedWindowIndex"]

    // --- 4. Navigate: Shift+Tab back ---
    header("4. Navigate back with Shift+Tab")
    info("Pressing Shift+Tab (previous window)...")
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand, .maskShift])
    wait(0.5)

    _ = takeScreenshot("03_after_shift_tab")

    test("Selection moved back") {
        let returned = selectionReturned(
            to: selectedWindowIndexBeforeNext,
            from: selectedWindowIndexAfterNext,
            readIndex: { readState()["selectedWindowIndex"] },
            pause: { wait(0.1) }
        )
        if !returned {
            info("  expected \(selectedWindowIndexBeforeNext ?? "nil") after \(selectedWindowIndexAfterNext ?? "nil"), got \(readState()["selectedWindowIndex"] ?? "nil")")
        }
        return returned
    }

    // --- 5. Close with Escape ---
    header("5. Close overlay with Escape")
    info("Pressing Escape...")
    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    wait(0.3)
    postFlagsChanged(flags: [])
    wait(0.5)

    _ = takeScreenshot("04_after_escape")

    test("Overlay closed") {
        return readState()["overlayVisible"] == "false"
    }

    // --- 6. Held Tab stops at the final window ---
    header("6. Held Tab stops at the final window")
    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.5)

    // Held cycling is rate limited, so repeats posted back to back are deliberately dropped.
    // Pacing them above that interval is what makes this a test of the clamp rather than of
    // the limiter.
    let heldTabRepeatInterval = AppSettings.defaultHeldCycleMinimumInterval * 1.3
    let heldTabWindowCount = Int(readState()["windowsInActiveSpace"] ?? "0") ?? 0
    for _ in 0..<(heldTabWindowCount + 2) {
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand], isAutoRepeat: true)
        wait(heldTabRepeatInterval)
    }
    wait(0.3)

    test("Held Tab remains on the last window") {
        heldTabWindowCount > 1
            && readState()["selectedWindowIndex"] == "\(heldTabWindowCount - 1)"
    }

    postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.3)

    test("A fresh Tab press wraps to the first window") {
        readState()["selectedWindowIndex"] == "0"
    }

    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    postFlagsChanged(flags: [])
    wait(0.3)

    // --- 7. Full commit cycle ---
    header("7. Full Cmd+Tab → Tab → Release Cmd (commit)")
    info("Step 1: Cmd+Tab hold...")
    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.5)

    _ = takeScreenshot("05_commit_overlay_open")

    info("Step 2: Tab to next window...")
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.3)

    _ = takeScreenshot("06_commit_after_tab")
    let committedWindowID = selectedStageWindowID().flatMap(CGWindowID.init)

    info("Step 3: Release Cmd (commit selection)...")
    postFlagsChanged(flags: [])
    wait(0.8)

    _ = takeScreenshot("07_after_commit")

    test("Overlay closed after commit") {
        guard let committedWindowID else { return false }
        return waitFor(timeout: 5) {
            readState()["overlayVisible"] == "false"
                && liveKeyboardFocus()?.windowID == committedWindowID
        }
    }

    // --- 8. Space mode with Cmd+Option+Tab ---
    header("8. Open Space Manager overlay (space mode) with Cmd+Option+Tab")
    info("Posting Cmd+Option+Tab...")
    postFlagsChanged(flags: [.maskCommand, .maskAlternate])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand, .maskAlternate])
    wait(1.0)

    _ = takeScreenshot("08_space_overlay_open")

    test("Overlay is visible (space mode)") {
        for _ in 0..<20 {
            if readState()["overlayVisible"] == "true" { return true }
            wait(0.1)
        }
        info("  overlayVisible = \(readState()["overlayVisible"] ?? "nil")")
        return false
    }

    info("Release Cmd (commit space switch)...")
    let committedDesktopIndex = Int(readState()["selectedSpaceIndex"] ?? "")
    let committedSpaceWindowID = selectedStageWindowID().flatMap(CGWindowID.init)
    postFlagsChanged(flags: [])
    wait(0.5)

    _ = takeScreenshot("09_after_space_switch")

    test("Overlay closed after space commit") {
        guard let committedDesktopIndex else { return false }
        let spaces = SpaceService()
        return waitFor(timeout: 5) {
            readState()["overlayVisible"] == "false"
                && spaces.currentDesktopIndex() == committedDesktopIndex
                && Int(readState()["activeSpaceIndex"] ?? "") == committedDesktopIndex
                && (committedSpaceWindowID == nil
                    || liveKeyboardFocus()?.windowID == committedSpaceWindowID)
        }
    }
}

@MainActor
func scenario_overlay_pointer() {
    // --- 9. Pointer hover and Command release ---
    header("9. Hover a window card and release Command")
    let pointerEventsBefore = eventCursor()

    // Section 8 commits a space switch, and which space that lands on follows the MRU order the
    // earlier sections happened to build — on a host with an empty last space it can be the one
    // with no windows at all. Hovering needs a card, so this section picks its own fixture rather
    // than inheriting whatever the previous one left showing.
    let populatedSpace = spaceWindowCounts(in: readState()).firstIndex { $0 > 0 }
    if let populatedSpace, Int(readState()["activeSpaceIndex"] ?? "") != populatedSpace {
        info("Switching to space \(populatedSpace), which has windows to hover")
        let landed = quickSwitch(to: populatedSpace, using: SpaceService())
        info("  Switch landed: \(landed)")
    }

    let hoverState = readState()
    let pointerTarget = firstWindowCenter(in: hoverState)
    info("  Hover layout inputs: activeSpaceIndex=\(hoverState["activeSpaceIndex"] ?? "nil")"
        + " aspects=\(activeSpaceCardAspects(in: hoverState))"
        + " windowIDs=\(hoverState["windowIDsBySpace"] ?? "nil")"
        + " overlayBounds=\(overlayBounds)")

    // Hovering needs a window card under the pointer, so an active space with no windows is a
    // missing fixture rather than a broken affordance. Reporting it as a failure sent the whole
    // section red when an earlier section had merely left the session on an empty space.
    if let pointerTarget {
        info("Placing pointer over the first window before opening the overlay at \(pointerTarget)")
        postMouseMove(to: pointerTarget)
        wait(0.3)

        postFlagsChanged(flags: [.maskCommand])
        wait(0.1)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        wait(0.8)

        test("A stationary pointer does not select or magnify a window") {
            events(since: pointerEventsBefore) {
                $0["event"] == "overlay_pointer_selection_changed"
            }.isEmpty
        }
        let keyboardSelectionBeforeHover = readState()["selectedWindowIndex"]

        let movedPoint = CGPoint(x: pointerTarget.x + 8, y: pointerTarget.y)
        info("Moving pointer within the first window to \(movedPoint)")
        postMouseMove(to: movedPoint)
        wait(0.5)
        let _ = takeScreenshot("10_pointer_hover")
        test("Moving the pointer enables hover selection") {
            let hoverEvents = events(since: pointerEventsBefore) {
                $0["event"] == "overlay_pointer_selection_changed"
            }
            return !hoverEvents.isEmpty
                && hoverEvents.last?["windowIndex"] == "0"
                && readState()["selectedWindowIndex"] == keyboardSelectionBeforeHover
        }
        test("Hovering a window card shows the pointing hand (KHA-1073)") {
            // The system cursor is readable from any process, so this sees what the user sees.
            var observed = "none"
            for _ in 0..<30 {
                if let cursor = NSCursor.currentSystem {
                    observed = "hotSpot=\(cursor.hotSpot) size=\(cursor.image.size)"
                    if cursor.hotSpot == NSCursor.pointingHand.hotSpot,
                       cursor.image.size == NSCursor.pointingHand.image.size {
                        return true
                    }
                }
                wait(0.1)
            }
            info("  Cursor over the card: \(observed); pointing hand is hotSpot="
                + "\(NSCursor.pointingHand.hotSpot) size=\(NSCursor.pointingHand.image.size)")
            return false
        }
        test("The pointing hand shows over the empty backdrop too (KHA-1073)") {
            // The overlay covers the display, so the pointer is over Debut's window even where
            // no card is drawn. Its corner holds no card.
            let corner = CGPoint(x: overlayBounds.minX + 6, y: overlayBounds.minY + 6)
            postMouseMove(to: corner)
            // Settled, not first seen: the hand left over from the card the pointer just left
            // would otherwise satisfy this before the backdrop had any say.
            wait(0.6)
            var observed = "none"
            var isHand = true
            for _ in 0..<5 {
                let cursor = NSCursor.currentSystem
                observed = cursor.map { "hotSpot=\($0.hotSpot) size=\($0.image.size)" } ?? "none"
                if cursor?.hotSpot != NSCursor.pointingHand.hotSpot
                    || cursor?.image.size != NSCursor.pointingHand.image.size {
                    isHand = false
                }
                wait(0.1)
            }
            if !isHand { info("  Cursor over the backdrop at \(corner): \(observed)") }
            // Back over the first card, so the Command release below still commits it.
            postMouseMove(to: movedPoint)
            wait(0.5)
            return isHand
        }
        postFlagsChanged(flags: [])
        wait(0.8)

        test("Releasing Command commits the pointer hover selection") {
            for _ in 0..<20 {
                let commitEvents = events(since: pointerEventsBefore) {
                    $0["event"] == "overlay_committed"
                }
                if !commitEvents.isEmpty,
                   commitEvents.last?["windowIndex"] == "0",
                   readState()["overlayVisible"] == "false" {
                    return true
                }
                wait(0.1)
            }
            return false
        }
        test("The pointing hand does not outlive the overlay (KHA-1073)") {
            // Closing the overlay under the pointer sends no hover-ended event to the card.
            var observed = "none"
            for _ in 0..<30 {
                if let cursor = NSCursor.currentSystem {
                    observed = "hotSpot=\(cursor.hotSpot) size=\(cursor.image.size)"
                    if cursor.image.size != NSCursor.pointingHand.image.size {
                        return true
                    }
                }
                wait(0.1)
            }
            info("  Cursor after the overlay closed: \(observed)")
            return false
        }
    } else {
        let reason = "The active space has no window card for the pointer to land on"
        skipTest("A stationary pointer does not select or magnify a window", reason: reason)
        skipTest("Moving the pointer enables hover selection", reason: reason)
        skipTest("Releasing Command commits the pointer hover selection", reason: reason)
    }

    // --- 9b. A click on the blank backdrop cancels (KHA-780) ---
    // The overlay panel covers the whole display, so this click lands on Debut even though it
    // looks like it lands on the desktop. It used to hide every other application.
    header("9b. Click away from the stages while holding Command")
    func shownApplications() -> Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isHidden
                && $0.bundleIdentifier != "com.thomplth.Debut"
        }.map(\.processIdentifier))
    }
    let shownBefore = shownApplications()
    let dismissEventsBefore = eventCursor()
    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    let overlayOpened = waitFor(timeout: 5) { readState()["overlayVisible"] == "true" }
    wait(0.5)
    let display = CGDisplayBounds(CGMainDisplayID())
    let blankPoint = CGPoint(x: display.minX + 12, y: display.midY)
    info("Clicking the blank backdrop at \(blankPoint)")
    postMouseClick(at: blankPoint)
    let dismissed = waitFor(timeout: 3) { readState()["overlayVisible"] == "false" }
    postFlagsChanged(flags: [])
    wait(0.8)

    test("A click away from the stages closes the overlay as a cancel") {
        overlayOpened && dismissed && !events(since: dismissEventsBefore) {
            $0["event"] == "overlay_tap_routed" && $0["target"] == "dismiss"
        }.isEmpty && !events(since: dismissEventsBefore) {
            $0["event"] == "overlay_dismissed_by_pointer"
        }.isEmpty
    }
    test("Cancelling from the backdrop hides no application") {
        let newlyHidden = shownBefore.subtracting(shownApplications())
        if !newlyHidden.isEmpty { info("  Newly hidden PIDs: \(newlyHidden.sorted())") }
        return overlayOpened && newlyHidden.isEmpty
    }
    test("Releasing Command after a backdrop cancel commits nothing") {
        overlayOpened && events(since: dismissEventsBefore) {
            $0["event"] == "overlay_committed"
        }.isEmpty
    }
}

@MainActor
func scenario_window_drop() {
    // --- 10. Window-drop stage refresh ---
    header("10. Window drop refreshes both stages immediately")
    if skipsSyntheticDrags {
        let reason = "GitHub-hosted macOS does not deliver synthetic drag gestures; run this check in Tart"
        skipTest("E2E found an empty destination space next to a populated one", reason: reason)
        skipDragTest("Dropping a window updates the source and destination space models")
        skipDragTest("The refreshed destination stage supports an immediate reverse drag")
        skipTest("Window-drop E2E cleanup restores the original spaces", reason: reason)
    } else {
    let originalDropState = readState()
    let originalSpaceCount = Int(originalDropState["spaceCount"] ?? "") ?? 0
    let originalWindowCounts = spaceWindowCounts(in: originalDropState)
    let screenBounds = CGDisplayBounds(CGMainDisplayID())
    let neutralPointerLocation = CGPoint(x: screenBounds.maxX - 4, y: screenBounds.maxY - 4)

    // This fixture used to press Cmd-N for a throwaway destination space. Spaces are desktops
    // now and Debut cannot make one, so the drop target has to be a desktop the host already
    // has: an empty space with a populated space before it. A single-desktop runner has none,
    // which is a reason to skip rather than to fail.
    let destinationSpaceIndex = originalWindowCounts.indices.first {
        $0 > 0 && originalWindowCounts[$0] == 0 && originalWindowCounts[$0 - 1] > 0
    } ?? -1
    let sourceSpaceIndex = destinationSpaceIndex - 1
    let dropFixtureSkipReason = destinationSpaceIndex < 0
        ? "This host has no empty desktop following a populated one; the drop fixture needs both"
        : nil

    postMouseMove(to: neutralPointerLocation)
    wait(0.5)

    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    wait(0.8)

    let preparedDropState = readState()
    let preparedWindowCounts = spaceWindowCounts(in: preparedDropState)
    let preparedCardAspects = spaceCardAspects(in: preparedDropState)
    // Stage geometry scales around whichever space is selected, and nothing selects the
    // destination for us now that it is not freshly created.
    let stageActiveSpaceIndex = Int(preparedDropState["selectedSpaceIndex"] ?? "") ?? 0
    let moveEventsBefore = eventCursor()
    func dragMovesSinceDropStarted() -> Int {
        events(since: moveEventsBefore) { $0["event"] == "window_move_previewed_by_drag" }.count
    }
    info("  Original drop state: spaces=\(originalSpaceCount), windows=\(originalWindowCounts)")
    info("  Drop layout inputs: selected=\(stageActiveSpaceIndex) aspects=\(preparedCardAspects)")
    info("  Drop fixture: source=\(sourceSpaceIndex), destination=\(destinationSpaceIndex), windows=\(preparedWindowCounts)")

    postMouseMove(to: neutralPointerLocation)
    wait(0.5)

    let emptyDestinationTest = "E2E found an empty destination space next to a populated one"
    if let reason = dropFixtureSkipReason {
        skipTest(emptyDestinationTest, reason: reason)
    } else {
        test(emptyDestinationTest) {
            preparedWindowCounts.indices.contains(sourceSpaceIndex)
                && preparedWindowCounts.indices.contains(destinationSpaceIndex)
                && preparedWindowCounts[sourceSpaceIndex] > 0
                && preparedWindowCounts[destinationSpaceIndex] == 0
                && preparedWindowCounts.count == originalSpaceCount
        }
    }

    postMouseMove(to: neutralPointerLocation)
    wait(0.3)

    // Drag a fixture document, not whichever card leads the stage. After an earlier commit the
    // lead card can be a system window the guest shows on the first desktop (one that refuses
    // focus), and the immediate reverse drag of that window intermittently failed.
    let sourceWindowIDs = SpaceController.decodeWindowIDs(preparedDropState["windowIDsBySpace"] ?? "")
    let fixtureIDs = currentFixtureWindowIDs()
    let dragWindowIndex = sourceWindowIDs.indices.contains(sourceSpaceIndex)
        ? sourceWindowIDs[sourceSpaceIndex].firstIndex(where: fixtureIDs.contains) : nil
    if dragWindowIndex == nil { info("  No fixture document card on the source stage; dragging its first card") }
    if preparedWindowCounts.indices.contains(sourceSpaceIndex),
       preparedWindowCounts.indices.contains(destinationSpaceIndex),
       let sourcePoint = windowCenter(
            spaceIndex: sourceSpaceIndex,
            windowIndex: dragWindowIndex ?? 0,
            cardAspects: preparedCardAspects,
            activeSpaceIndex: stageActiveSpaceIndex,
            inactiveScale: CGFloat(interactionSettings.appearance(for: reportedCardStyle).inactiveStageScale)
       ),
       let dropPoint = dragViewDropPoint(
            cardAspects: preparedCardAspects,
            sourceSpaceIndex: sourceSpaceIndex,
            sourceWindowIndex: dragWindowIndex ?? 0,
            destinationSpaceIndex: destinationSpaceIndex
       ) {
        info("  Drag path: \(sourcePoint) -> \(dropPoint)")
        postMouseDrag(from: sourcePoint, to: dropPoint)
        for _ in 0..<(skipsSyntheticDrags ? 0 : 30) {
            if dragMovesSinceDropStarted() > 0 {
                break
            }
            wait(0.1)
        }

        let movedDropState = readState()
        let movedWindowCounts = spaceWindowCounts(in: movedDropState)
        let movedCardAspects = spaceCardAspects(in: movedDropState)
        info("  State after drop: windows=\(movedWindowCounts)")
        let _ = takeScreenshot("11_window_drop_refreshed")
        test("Dropping a window updates the source and destination space models") {
            dragMovesSinceDropStarted() > 0
                && movedWindowCounts.indices.contains(sourceSpaceIndex)
                && movedWindowCounts.indices.contains(destinationSpaceIndex)
                && movedWindowCounts[sourceSpaceIndex] == preparedWindowCounts[sourceSpaceIndex] - 1
                && movedWindowCounts[destinationSpaceIndex] == 1
        }

        wait(0.4)
        // Where the dropped card rests once the overlay is back to normal. Gaining the card
        // resizes the destination stage and moves every stage after it, so the pickup has to
        // come from the state after the drop: the layout from before it put this point on an
        // empty stage further down, and the reverse drag picked up nothing (KHA-823).
        let movedSelectedSpaceIndex = Int(movedDropState["selectedSpaceIndex"] ?? "")
            ?? destinationSpaceIndex
        let movedActiveSpaceIndex = Int(movedDropState["activeSpaceIndex"] ?? "")
            ?? stageActiveSpaceIndex
        let inactiveScale = CGFloat(interactionSettings.appearance(for: reportedCardStyle).inactiveStageScale)
        if let centered = windowCenter(
            spaceIndex: destinationSpaceIndex,
            windowIndex: 0,
            cardAspects: movedCardAspects,
            activeSpaceIndex: movedSelectedSpaceIndex,
            inactiveScale: inactiveScale
        ),
           let offset = focusedStackOffset(
            cardAspects: movedCardAspects,
            activeSpaceIndex: movedActiveSpaceIndex,
            focusedSpaceIndex: movedSelectedSpaceIndex,
            inactiveScale: inactiveScale
        ),
           let returnedSpacePoint = dragViewDropPoint(
            cardAspects: movedCardAspects,
            sourceSpaceIndex: destinationSpaceIndex,
            sourceWindowIndex: 0,
            destinationSpaceIndex: sourceSpaceIndex
        ) {
            // Pick the card up where the normal overlay rests it, then drop it on the source
            // stage as the drag view draws it.
            let cardCenter = CGPoint(x: centered.x, y: centered.y + offset)
            let cardHeight = drawnMetrics(cardAspects: movedCardAspects).cardHeight
                * pow(inactiveScale, CGFloat(abs(destinationSpaceIndex - movedSelectedSpaceIndex)))
            let destinationPoint = visiblePickupPoint(cardCenter: cardCenter, cardHeight: cardHeight)
            info("  Reverse drag path: \(destinationPoint) -> \(returnedSpacePoint)"
                + " (selected=\(movedSelectedSpaceIndex), active=\(movedActiveSpaceIndex),"
                + " card centre=\(cardCenter), card height=\(cardHeight), overlay=\(overlayBounds))")
            postMouseDrag(from: destinationPoint, to: returnedSpacePoint)
            for _ in 0..<(skipsSyntheticDrags ? 0 : 30) {
                if dragMovesSinceDropStarted() > 1 {
                    break
                }
                wait(0.1)
            }
            test("The refreshed destination stage supports an immediate reverse drag") {
                dragMovesSinceDropStarted() > 1
                    && spaceWindowCounts(in: readState()) == preparedWindowCounts
            }
        } else {
            if skipsSyntheticDrags {
                skipDragTest("The refreshed destination stage supports an immediate reverse drag")
            } else {
                reportDragGeometryFailure("The refreshed destination stage supports an immediate reverse drag",
                                          reason: "Could not calculate the reverse window-drop path")
            }
        }
    } else if let reason = dropFixtureSkipReason {
        skipTest("Dropping a window updates the source and destination space models", reason: reason)
        skipTest("The refreshed destination stage supports an immediate reverse drag", reason: reason)
    } else {
        reportDragGeometryFailure("Dropping a window updates the source and destination space models",
                                  reason: "Could not calculate the window-drop path")
        skipTest("The refreshed destination stage supports an immediate reverse drag",
                 reason: "The forward drag path was unavailable")
    }
    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    postFlagsChanged(flags: [])
    wait(0.5)

    test("Window-drop E2E cleanup restores the original spaces") {
        readState()["spaceCount"] == "\(originalSpaceCount)"
            && spaceWindowCounts(in: readState()) == originalWindowCounts
    }
    }
}

@MainActor
func scenario_overlay_keyboard_move() {
    // --- 10b. Moving a window between spaces with the keyboard ---
    // The pointer path above is a synthetic drag, which neither hosted nor virtualized macOS
    // delivers, so on every disposable host it is a skip. The keyboard path reaches the same
    // bridged window-server move and *is* delivered, which makes this the only place a cross-space
    // move is actually proven off a developer's machine.
    //
    // The model is not the evidence. A refused bridge move must not update the model either, so
    // asking the window server where the window ended up is what separates a real move from a
    // plausible-looking one.
    header("10b. Moving a window between spaces with the keyboard")

    let keyboardMoveSpaceService = SpaceService()
    let keyboardMoveSpaceCount = Int(readState()["spaceCount"] ?? "") ?? 0

    if keyboardMoveSpaceCount < 2 {
        skipTest("A keyboard move puts the window on the next space's desktop",
                 reason: "This host has one desktop, so there is no space to move a window to")
        skipTest("The keyboard move is reported and lands the window where the model says",
                 reason: "This host has one desktop, so there is no space to move a window to")
    } else if !keyboardMoveSpaceService.canMoveWindows {
        let reason = "The bridged window-server move is inert on this host, so a move must be refused"
        skipTest("A keyboard move puts the window on the next space's desktop", reason: reason)
        skipTest("The keyboard move is reported and lands the window where the model says", reason: reason)
    } else {
        let movesBefore = eventCursor()

        postFlagsChanged(flags: [.maskCommand])
        wait(0.1)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        wait(0.8)

        // Select a space that has a window to move and a space below it to receive one.
        let openState = readState()
        let openCounts = spaceWindowCounts(in: openState)
        let originSpace = openCounts.indices.first {
            $0 < openCounts.count - 1 && openCounts[$0] > 0
        } ?? -1

        if originSpace < 0 {
            postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
            postFlagsChanged(flags: [])
            skipTest("A keyboard move puts the window on the next space's desktop",
                     reason: "No space has a window with a space below it to receive one")
            skipTest("The keyboard move is reported and lands the window where the model says",
                     reason: "No space has a window with a space below it to receive one")
        } else {
            // Digits select a space inside the open overlay and are 1-based. Option+Down would have
            // swapped two spaces rather than selecting one.
            //
            // The digit is pressed unconditionally. The overlay opens on whichever space is active,
            // not on space 1, so treating space 1 as already selected measured one space and moved a
            // window out of another — and the counts still shifted by one either way, which is what
            // made the mismatch look like a plausible pass.
            postKeyDown(keyCode: digitKeyCode(originSpace + 1), flags: [.maskCommand])
            let originSelected = waitFor {
                Int(readState()["selectedSpaceIndex"] ?? "") == originSpace
            }
            let beforeCounts = spaceWindowCounts(in: readState())
            info("  Keyboard move: space \(originSpace) -> \(originSpace + 1), windows=\(beforeCounts)")

            postKeyDown(keyCode: CGKeyCode(kVK_DownArrow), flags: [.maskCommand])
            wait(1.0)

            let previewEvents = events(since: movesBefore) { $0["event"] == "window_moved_by_key" }
            let previewCounts = spaceWindowCounts(in: readState())
            let waitedForCommit = previewEvents.isEmpty
            info("  Before Cmd release: windows=\(previewCounts), committed=\(!waitedForCommit)")
            let _ = takeScreenshot("12_keyboard_window_move")

            postFlagsChanged(flags: [])
            for _ in 0..<30 {
                if !events(since: movesBefore, where: { $0["event"] == "window_moved_by_key" }).isEmpty,
                   readState()["overlayVisible"] == "false" {
                    break
                }
                wait(0.1)
            }

            let committedEvents = events(since: movesBefore)
            let moveEvents = committedEvents.filter { $0["event"] == "window_moved_by_key" }
            let moveEventIndex = committedEvents.lastIndex { $0["event"] == "window_moved_by_key" }
            let spaceSwitchIndex = committedEvents.lastIndex { $0["event"] == "space_switched" }
            let windowMovePrecededSpaceSwitch = moveEventIndex.map { moveIndex in
                spaceSwitchIndex.map { moveIndex < $0 } ?? false
            } ?? false
            let committedCounts = spaceWindowCounts(in: readState())
            // Eight clauses reporting one bit is unfalsifiable after the fact; name the failing one.
            info("""
                  Keyboard move commit: originSelected=\(originSelected) \
                waitedForCommit=\(waitedForCommit) \
                moveEvents=\(moveEvents.count) \
                movePrecededSwitch=\(windowMovePrecededSpaceSwitch) \
                moveIndex=\(moveEventIndex.map(String.init) ?? "nil") \
                switchIndex=\(spaceSwitchIndex.map(String.init) ?? "nil") \
                preview=\(previewCounts) committed=\(committedCounts) before=\(beforeCounts)
                """)
            test("The keyboard move is reported and lands the window where the model says") {
                originSelected
                    && waitedForCommit
                    && !moveEvents.isEmpty
                    && windowMovePrecededSpaceSwitch
                    && previewCounts == committedCounts
                    && committedCounts.indices.contains(originSpace + 1)
                    && committedCounts[originSpace] == beforeCounts[originSpace] - 1
                    && committedCounts[originSpace + 1] == beforeCounts[originSpace + 1] + 1
            }

            test("A keyboard move puts the window on the next space's desktop") {
                guard let moved = moveEvents.last,
                      let windowID = UInt32(moved["windowID"] ?? ""),
                      let reportedSpace = Int(moved["toSpaceIndex"] ?? "")
                else { return false }
                return keyboardMoveSpaceService.desktopIndex(forWindow: windowID) == reportedSpace
            }

            // Put it back so later sections see the space layout they were written against.
            postFlagsChanged(flags: [.maskCommand])
            wait(0.1)
            postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
            wait(0.8)
            postKeyDown(keyCode: CGKeyCode(kVK_UpArrow), flags: [.maskCommand])
            wait(0.2)
            postFlagsChanged(flags: [])
            wait(0.5)

            test("The keyboard move is reversible") {
                spaceWindowCounts(in: readState()) == beforeCounts
            }
        }
    }
}

@MainActor
func scenario_overlay_fullscreen() {
    // --- 11. Fullscreen Spaces ---
    // A fullscreen app owns a Space of its own, which is not a space and never gets one. The
    // stages have to reach it anyway, or the activation shortcut is dead exactly where the user
    // cannot see their other windows.
    header("11. Overlay inside a fullscreen Space")

    let fullscreenFixture = NSRunningApplication
        .runningApplications(withBundleIdentifier: "com.apple.TextEdit")
        .first
    let fullscreenWindow = fullscreenFixture.flatMap {
        $0.activate()
        wait(1)
        return focusedWindowElement(for: $0.processIdentifier)
    }
    let enteredFullscreen = fullscreenWindow.map { setWindowFullscreen($0, true) } ?? false

    if enteredFullscreen {
        // The Space animation keeps running after the attribute flips. Debut learns which window
        // has focus from that app's focus report, which a just-launched fixture or Debut can
        // deliver late; give it that long, and let the check below fail if it never arrives.
        wait(2)
        _ = waitFor(timeout: 5) { readState()["focusedWindowFullscreen"] == "true" }
        postFlagsChanged(flags: [.maskCommand])
        wait(0.1)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        wait(1.5)
        let _ = takeScreenshot("11_overlay_in_fullscreen")

        test("Overlay opens over a fullscreen Space") {
            for _ in 0..<30 {
                if readState()["overlayVisible"] == "true" { return true }
                wait(0.1)
            }
            info("  overlayVisible = \(readState()["overlayVisible"] ?? "nil")")
            return false
        }

        // Debut opening a session says nothing about the window arriving. This is the check that
        // fails when the window server refuses the overlay the fullscreen Space.
        test("The overlay window reaches the fullscreen Space") {
            for _ in 0..<30 {
                if overlayWindowIsOnScreen() { return true }
                wait(0.1)
            }
            info("  No overlay-sized Debut window is on screen while the fullscreen Space shows")
            return false
        }

        test("Debut presents knowing the focused window was fullscreen") {
            let fullscreenState = readState()["focusedWindowFullscreen"] ?? "nil"
            if fullscreenState != "true" { info("  focusedWindowFullscreen = \(fullscreenState)") }
            return fullscreenState == "true"
        }

        info("Releasing Cmd to commit the selection...")
        postFlagsChanged(flags: [])
        wait(2)

        // Only that the session commits, not that macOS finished moving Spaces. Debut's part is
        // `NSRunningApplication.activate()`; the Space animation that follows is the system's, and a
        // guest VM does not reliably deliver it.
        test("Releasing the modifier commits the session from a fullscreen Space") {
            for _ in 0..<50 {
                if readState()["overlayVisible"] == "false" { return true }
                wait(0.1)
            }
            info("  overlayVisible = \(readState()["overlayVisible"] ?? "nil")")
            return false
        }

        if let fullscreenWindow {
            fullscreenFixture?.activate()
            wait(1)
            if !setWindowFullscreen(fullscreenWindow, false) {
                info("The fixture window did not leave fullscreen; the next scenario relaunches Debut")
            }
            wait(1)
        }
    } else {
        let reason = fullscreenFixture == nil
            ? "The TextEdit fixture is not running"
            : "The guest did not complete the fullscreen Space transition"
        skipTest("Overlay opens over a fullscreen Space", reason: reason)
        skipTest("The overlay window reaches the fullscreen Space", reason: reason)
        skipTest("Debut presents knowing the focused window was fullscreen", reason: reason)
        skipTest("Releasing the modifier commits the session from a fullscreen Space", reason: reason)
    }

    postFlagsChanged(flags: [])
    postKeyDown(keyCode: CGKeyCode(kVK_Escape))
    postKeyUp(keyCode: CGKeyCode(kVK_Escape))
    wait(0.5)
}

@MainActor
func scenario_custom_activation() {
    // --- 12. Customized global activation ---
    header("12. Customized global activation")
    let stoppedBeforeCustomization = terminateDebutAndWait()

    let originalSettingsData = try? Data(contentsOf: settingsFile)
    var customizedSettings = (try? settingsStore.loadSettings()) ?? AppSettings()
    customizedSettings.keyBindings.bindings[.activateNextWindow] = KeyCombo(
        keyCode: kVK_ANSI_B,
        command: true
    )
    try? settingsStore.saveSettings(customizedSettings)

    clearDiagnosticFile()
    let customizedApplication = launchDebut()
    let customizedApplicationReady = waitForDebutReady(customizedApplication)
    let customizedActivationBefore = eventCursor()
    postFlagsChanged(flags: [.maskCommand])
    wait(0.1)
    postKeyDown(keyCode: CGKeyCode(kVK_ANSI_B), flags: [.maskCommand])
    wait(0.8)

    test("A persisted custom shortcut replaces Command-Tab activation") {
        stoppedBeforeCustomization
            && customizedApplicationReady
            && readState()["overlayVisible"] == "true"
            && !events(since: customizedActivationBefore) {
                $0["event"] == "key_event" && $0["keyEvent"] == "cmdTabHold"
            }.isEmpty
    }

    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    postFlagsChanged(flags: [])
    _ = terminateDebutAndWait()
    if let originalSettingsData {
        try? originalSettingsData.write(to: settingsFile, options: .atomic)
    } else {
        try? FileManager.default.removeItem(at: settingsFile)
    }
}

@MainActor
func scenario_navigation_controls() {
    // --- Launch feature controls: read the actual desktop after intercepted input. ---
    header("Launch feature controls")
    let (featureReady, featureSettingsBackup) = launchWithFeatureControls()
    let featureSpaces = SpaceService()

    if featureSpaces.userDesktops().count >= 2 {

        let baselineReady = quickSwitch(to: 0, using: featureSpaces)
        let controlArrowBefore = eventCursor()
        postControlArrow(kVK_RightArrow)
        test("Enabled Control-arrow reaches the adjacent real desktop through Debut") {
            // The desktop can land before the coalesced diagnostic write carries the claim, so
            // both are awaited together rather than reading the events once at arrival.
            let reached = featureReady && baselineReady && waitForClaimedNavigation(
                isAtEndpoint: { featureSpaces.currentDesktopIndex() == 1 },
                wasClaimed: { !events(since: controlArrowBefore) {
                    $0["keyEvent"] == "switchAdjacentSpace(1)"
                }.isEmpty },
                waitUntil: { waitFor($0) }
            )
            if !reached {
                info("  Control-arrow: ready=\(featureReady) baseline=\(baselineReady) "
                    + "desktop=\(String(describing: featureSpaces.currentDesktopIndex())) "
                    + "events=\(events(since: controlArrowBefore))")
            }
            return reached
        }
        wait(0.5)
        let swipeBefore = eventCursor()
        postPhysicalSwipeGesture(progress: -0.6, commitDelay: 0.25)
        info("Swipe result: desktop=\(String(describing: featureSpaces.currentDesktopIndex())) events=\(events(since: swipeBefore) { ($0["event"] ?? "").contains("swipe") || ($0["keyEvent"] ?? "").contains("Adjacent") })")
        test("A desktop swipe reaches the previous desktop without recapturing its replacement") {
            waitFor { featureSpaces.currentDesktopIndex() == 0 }
                && !events(since: swipeBefore) { $0["keyEvent"] == "switchAdjacentSpace(-1)" }.isEmpty
        }

        let burstEventsBefore = eventCursor()
        let burstModelReady = waitFor { readState()["activeSpaceIndex"] == "0" }
        let burstStack = featureSpaces.spaceTopology().stacks.first
        let burstOriginIndex = burstStack?.currentSpaceIndex
        postPhysicalSwipeGesture(progress: 0.6)
        wait(0.03)
        postPhysicalSwipeGesture(progress: 0.6)
        wait(1.7)
        let burstEndpointIndex = featureSpaces.spaceTopology().stacks.first?.currentSpaceIndex
        let burstReachedEndpoint = burstOriginIndex.flatMap { origin in
            burstEndpointIndex.map { endpoint in
                endpoint > origin && endpoint <= origin + 2
            }
        } ?? false
        var burstReverseStepsCompleted = true
        if let origin = burstOriginIndex, let endpoint = burstEndpointIndex, endpoint > origin {
            for expected in stride(from: endpoint - 1, through: origin, by: -1) {
                postPhysicalSwipeGesture(progress: -0.6)
                let completed = waitFor {
                    featureSpaces.spaceTopology().stacks.first?.currentSpaceIndex == expected
                }
                burstReverseStepsCompleted = burstReverseStepsCompleted && completed
                if !completed { break }
                wait(0.3)
            }
        } else {
            burstReverseStepsCompleted = false
        }
        let burstReturned = burstReverseStepsCompleted
            && featureSpaces.currentDesktop() == burstStack?.currentDesktopID
        let burstEvents = events(since: burstEventsBefore) {
            ($0["keyEvent"] ?? "").contains("switchAdjacentSpace")
        }.count
        info(
            "Rapid swipe recovery: modelReady=\(burstModelReady) "
                + "endpoint=\(burstReachedEndpoint) returned=\(burstReturned) "
                + "events=\(burstEvents)"
        )
        test("Rapid consecutive trackpad swipes cannot leave later navigation coalesced") {
            burstModelReady && burstReachedEndpoint && burstReturned
                && burstEvents >= 2
        }

        // The burst above can leave a stalled switch for the watchdog to abandon, and Mission Control
        // asked for during that settling opens late. Start from a quiet desktop.
        _ = dismissSystemWindowOverview()
        wait(1.0)
        // Where the Dock's overview backdrop stays up on an ordinary desktop (the macOS 27.0
        // guest), Debut cannot trust it and has no live Mission Control reading at input time
        // (KHA-1137). Those two checks are a known limitation there, not a regression.
        let untrustedBackdrop = dockBackdropStaysOnDesktop()
        let overviewRequestedAt = Date()
        let usesLiveBackdrop = isRemoteCI && !untrustedBackdrop
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        toggleSystemWindowOverview(mode: 0)
        let overviewReadyForInput = waitFor(timeout: 8) {
            systemWindowOverviewActive() && (!usesLiveBackdrop || dockBackdropOnScreen())
        }
        info(
            "Mission Control opened=\(overviewReadyForInput) after "
                + String(format: "%.1fs", Date().timeIntervalSince(overviewRequestedAt))
                + " markers=\(systemOverviewMarkers())"
        )
        if !overviewReadyForInput { _ = takeScreenshot("mission_control_missing") }

        func stayedNative(_ input: String, send: () -> Void) -> Bool {
            let cursor = eventCursor()
            send()
            if !usesLiveBackdrop { wait(0.3) }
            var observations: [[String: String]] = []
            let received = waitFor {
                observations = events(since: cursor) {
                    $0["event"] == "desktop_navigation_input_yielded"
                        || $0["event"] == "desktop_swipe_claimed"
                        || ($0["keyEvent"] ?? "").contains("switchAdjacentSpace")
                }
                return !usesLiveBackdrop || !observations.isEmpty
            }
            info("Mission Control \(input): received=\(received) events=\(observations)")
            return received && observations.allSatisfy {
                $0["event"] == "desktop_navigation_input_yielded"
                    && (!usesLiveBackdrop || $0["reason"] == "dockOverviewActive")
            }
        }

        let overviewSwipeStayedNative = stayedNative("swipe") { postPhysicalSwipeGesture(progress: 0.6) }
        let overviewArrowStayedNative = stayedNative("Control-arrow") { postControlArrow(kVK_RightArrow) }
        let resumedAfterOverview = dismissSystemWindowOverview()

        if untrustedBackdrop {
            let reason = "the Dock's overview backdrop never orders out on this host (KHA-1137)"
            skipTest("Control-arrow stays native inside Mission Control", reason: reason)
            skipTest("Trackpad swipes stay native inside Mission Control", reason: reason)
        } else {
            test("Control-arrow stays native inside Mission Control") {
                overviewReadyForInput && overviewArrowStayedNative
            }
            test("Trackpad swipes stay native inside Mission Control") {
                overviewReadyForInput && overviewSwipeStayedNative
            }
        }

        // The layer-18 overview marker disappears at the start of Dock's dismissal animation.
        // Let that native transition settle before asking the event tap to prove its next claimed
        // shortcut; events posted into the transition can be discarded before they reach Debut.
        wait(0.5)
        let resetAfterOverview = quickSwitch(to: 0, using: featureSpaces)
        let recoveryEventsBefore = eventCursor()
        let requiresLegacyOverviewRecovery =
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
        postControlArrow(kVK_RightArrow)
        let modernRecoveryReachedEndpoint = requiresLegacyOverviewRecovery
            ? false
            : waitFor { featureSpaces.currentDesktopIndex() == 1 }
        wait(0.3)
        let yieldedNavigationEvents = readEvents().filter {
            $0["event"] == "desktop_navigation_input_yielded"
        }
        let newYieldedNavigationEvents = events(since: recoveryEventsBefore) {
            $0["event"] == "desktop_navigation_input_yielded"
        }
        let firstPostOverviewInputWasYielded = newYieldedNavigationEvents.contains {
            $0["reason"] == "dockOverviewActive"
                || $0["reason"] == "dockOverviewRecovery"
        }
        info(
            "Overview recovery: markerGone=\(resumedAfterOverview) reset=\(resetAfterOverview) "
                + "desktop=\(String(describing: featureSpaces.currentDesktopIndex())) "
                + "yielded=\(yieldedNavigationEvents)"
        )
        test("The first switch after Mission Control follows Dock recovery policy") {
            guard resumedAfterOverview && resetAfterOverview else { return false }
            if requiresLegacyOverviewRecovery {
                return firstPostOverviewInputWasYielded
            }
            return modernRecoveryReachedEndpoint && !firstPostOverviewInputWasYielded
        }

        wait(0.5)
        // On macOS 26, session-posted keyboard events do not invoke Dock's symbolic-hotkey action,
        // so the native recovery chord above proves passthrough but cannot move the VM's desktop.
        // On newer systems the first chord already moved. Return to desktop 0 so the next right
        // chord has the same endpoint on both systems and must cause a new switch.
        let resumedBaselineReady = quickSwitch(to: 0, using: featureSpaces)
        // Counted from just before this chord: on macOS 27 the recovery chord above is already
        // claimed, and must not stand in for this one.
        let resumedEventsBefore = eventCursor()
        postControlArrow(kVK_RightArrow)
        test("Faster desktop switching resumes after Mission Control recovery") {
            let resumed = resumedBaselineReady && waitForClaimedNavigation(
                isAtEndpoint: { featureSpaces.currentDesktopIndex() == 1 },
                wasClaimed: { !events(since: resumedEventsBefore) {
                    $0["keyEvent"] == "switchAdjacentSpace(1)"
                }.isEmpty },
                waitUntil: { waitFor($0) }
            )
            if !resumed {
                info("  Resumed navigation: baseline=\(resumedBaselineReady) "
                    + "desktop=\(String(describing: featureSpaces.currentDesktopIndex())) "
                    + "events=\(events(since: resumedEventsBefore))")
            }
            return resumed
        }

    } else {
        test("Launch input fixture has at least two desktops") { false }
    }
    let commandTabBefore = eventCursor()
    postFlagsChanged(flags: .maskCommand)
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
    wait(0.3)
    test("Disabled workspace isolation leaves Command-Tab to macOS") {
        let state = readState()
        return state["eventTapRunning"] == "true"
            && Int(state["spaceCount"] ?? "") != nil
            && state["overlayVisible"] == "false"
            && events(since: commandTabBefore) { $0["keyEvent"] == "cmdTabHold" }.isEmpty
    }
    postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
    postFlagsChanged(flags: [])
    finishFeatureControls(settingsBackup: featureSettingsBackup)
}

@MainActor
func scenario_fullscreen_navigation() {
    header("Fullscreen Space navigation")
    let (featureReady, featureSettingsBackup) = launchWithFeatureControls()
    let featureSpaces = SpaceService()
    if featureReady, featureSpaces.userDesktops().count >= 2, quickSwitch(to: 0, using: featureSpaces) {
        // A fullscreen window inserts a non-desktop Space into Mission Control's order. Both
        // physical adjacent inputs must start from that real position, and the reverse input must
        // be able to enter it again even when Dock placed it at the first or last edge.
        let fullscreenNavigationFixture = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.TextEdit")
            .first
        let fullscreenNavigationWindow = fullscreenNavigationFixture.flatMap {
            $0.activate()
            wait(1)
            return focusedWindowElement(for: $0.processIdentifier)
        }
        let fullscreenNavigationEntered = fullscreenNavigationWindow.map {
            setWindowFullscreen($0, true)
        } ?? false
        wait(fullscreenNavigationEntered ? 2 : 0)

        if fullscreenNavigationEntered,
           let stack = featureSpaces.spaceTopology().stacks.first,
           let fullscreenSpaceID = stack.currentDesktopID,
           let fullscreenIndex = stack.currentSpaceIndex,
           stack.currentDesktopIndex == nil {
            let offset = stack.orderedSpaceIDs.indices.contains(fullscreenIndex + 1) ? 1 : -1
            let adjacentIndex = fullscreenIndex + offset
            let adjacentSpaceID = stack.orderedSpaceIDs[adjacentIndex]
            let arrow = offset > 0 ? kVK_RightArrow : kVK_LeftArrow
            let reverseArrow = offset > 0 ? kVK_LeftArrow : kVK_RightArrow
            let controlEventsBefore = eventCursor()

            postControlArrow(arrow)
            let controlLeftFullscreen = waitFor {
                featureSpaces.currentDesktop() == adjacentSpaceID
            }
            postControlArrow(reverseArrow)
            let controlReturnedFullscreen = waitFor {
                featureSpaces.currentDesktop() == fullscreenSpaceID
            }
            // The key-event diagnostics trail the moves they record (KHA-1106).
            var controlEvents = 0
            _ = waitFor {
                controlEvents = events(since: controlEventsBefore) {
                    ($0["keyEvent"] ?? "").contains("switchAdjacentSpace")
                }.count
                return controlEvents >= 2
            }
            info(
                "Fullscreen Control-arrow: order=\(stack.orderedSpaceIDs) "
                    + "fullscreen=\(fullscreenSpaceID) adjacent=\(adjacentSpaceID) "
                    + "left=\(controlLeftFullscreen) returned=\(controlReturnedFullscreen) "
                    + "events=\(controlEvents)"
            )
            if controlEvents < 2 {
                info("    Overview markers in fullscreen: \(systemOverviewMarkers())")
                // Which press went unclaimed, and whether Debut saw it at all.
                for event in events(since: controlEventsBefore) {
                    let details = event.keys.sorted()
                        .filter { !["event", "timestamp", "uptimeNanoseconds"].contains($0) }
                        .map { "\($0)=\(event[$0] ?? "")" }.joined(separator: " ")
                    info("    \(event["event"] ?? "?") \(details)")
                }
            }
            test("Control-arrow leaves and re-enters a fullscreen Space through Debut") {
                controlLeftFullscreen && controlReturnedFullscreen
                    && controlEvents >= 2
            }

            wait(0.5)
            let swipeEventUptimeBefore = eventCursor()
            postPhysicalSwipeGesture(progress: offset > 0 ? 0.6 : -0.6)
            let swipeLeftFullscreen = waitFor {
                featureSpaces.currentDesktop() == adjacentSpaceID
            }
            wait(0.5)
            postPhysicalSwipeGesture(progress: offset > 0 ? -0.6 : 0.6)
            let swipeReturnedFullscreen = waitFor {
                featureSpaces.currentDesktop() == fullscreenSpaceID
            }
            let swipeEventsSettled = waitFor {
                events(since: swipeEventUptimeBefore) {
                    ($0["keyEvent"] ?? "").contains("switchAdjacentSpace")
                }.count >= 2
            }
            let swipeEventsAfter = events(since: swipeEventUptimeBefore) {
                ($0["keyEvent"] ?? "").contains("switchAdjacentSpace")
            }.count
            info(
                "Fullscreen trackpad: left=\(swipeLeftFullscreen) "
                    + "returned=\(swipeReturnedFullscreen) "
                    + "newEvents=\(swipeEventsAfter)"
            )
            test("Trackpad swipe leaves and re-enters a fullscreen Space through Debut") {
                swipeLeftFullscreen && swipeReturnedFullscreen
                    && swipeEventsSettled
            }
        } else {
            let reason = "The TextEdit fixture did not enter a navigable fullscreen Space"
            skipTest("Control-arrow leaves and re-enters a fullscreen Space through Debut", reason: reason)
            skipTest("Trackpad swipe leaves and re-enters a fullscreen Space through Debut", reason: reason)
        }

        if let fullscreenNavigationWindow {
            fullscreenNavigationFixture?.activate()
            wait(0.5)
            _ = setWindowFullscreen(fullscreenNavigationWindow, false)
            wait(1)
        }
    } else {
        test("Fullscreen navigation fixture has Debut ready on the first of two desktops") { false }
    }
    finishFeatureControls(settingsBackup: featureSettingsBackup)
}

@MainActor
func scenario_system_duration_transition() {
    // --- System-duration Command-Tab transition with the faster-desktop master disabled. ---
    header("System-duration Command-Tab desktop transition")
    let nativeTransitionSettingsBackup = try? Data(contentsOf: settingsFile)
    let nativeTransitionSpaces = SpaceService()
    let nativeFixtureDesktopReady = nativeTransitionSpaces.currentDesktopIndex() == 0
        || (nativeTransitionSpaces.switchToDesktop(index: 0)
            && waitFor { nativeTransitionSpaces.currentDesktopIndex() == 0 })
    let nativeTransitionWindows = AccessibilityWindowService()
    let nativeTransitionFixtureURL = writeFixtureFile(
        named: "native-desktop-transition.txt",
        contents: "Debut native desktop transition fixture\n"
    )
    let nativeTransitionFixturePID = launchNewTextEditInstance(opening: [nativeTransitionFixtureURL])
    let nativeTransitionFixtureReady = nativeTransitionFixturePID > 0 && waitFor(timeout: 15) {
        nativeTransitionWindows.listWindows().contains {
            $0.ownerPID == nativeTransitionFixturePID
                && nativeTransitionSpaces.desktopIndex(forWindow: $0.windowID) != nil
        }
    }
    let nativeTransitionFixture = nativeTransitionWindows.listWindows().first {
        $0.ownerPID == nativeTransitionFixturePID
            && nativeTransitionSpaces.desktopIndex(forWindow: $0.windowID) != nil
    }

    // Two desktops away, so a route that walks through the one between is visible: macOS's own
    // Switch to Desktop N never shows it, and a hop-by-hop Dock route shows it for a whole slide.
    if nativeFixtureDesktopReady,
       nativeTransitionSpaces.desktopCount() >= 3,
       let fixture = nativeTransitionFixture,
       let originalDesktop = nativeTransitionSpaces.desktopIndex(forWindow: fixture.windowID),
       let sourceDesktop = nativeTransitionSpaces.currentDesktopIndex() {
        let targetDesktop = sourceDesktop == 0 ? 2 : 0
        let intermediateDesktop = 1
        nativeTransitionSpaces.moveWindow(windowID: fixture.windowID, toDesktop: targetDesktop)
        let fixturePlaced = waitFor {
            nativeTransitionSpaces.desktopIndex(forWindow: fixture.windowID) == targetDesktop
        }
        let nativeTransitionSource = nativeTransitionWindows.listWindows().first {
            $0.ownerPID != fixture.ownerPID
                && nativeTransitionSpaces.desktopIndex(forWindow: $0.windowID) == sourceDesktop
        }
        let nativeTransitionSourceReady = nativeTransitionSource.map { source in
            nativeTransitionWindows.frontWindow(
                windowID: source.windowID,
                ownerPID: source.ownerPID
            ) && waitFor {
                nativeTransitionWindows.frontmostApplicationPID() == source.ownerPID
            }
        } ?? false

        var nativeSettings = (try? settingsStore.loadSettings()) ?? AppSettings()
        nativeSettings.features.workspaceIsolation = true
        nativeSettings.features.numberShortcuts = true
        nativeSettings.features.controlArrows = false
        nativeSettings.features.trackpadSwipes = true
        nativeSettings.features.setFasterDesktopSwitching(false)
        try? settingsStore.saveSettings(nativeSettings)
        clearDiagnosticFile()
        let nativeApplicationReady = waitForDebutReady(launchDebut())
        let fixtureTracked = waitFor(timeout: 8) {
            (readState()["windowIDsBySpace"] ?? "").split { $0 == ";" || $0 == "," }
                .contains(Substring(String(fixture.windowID)))
        }

        let restoredSettings = try? settingsStore.loadSettings()
        test("The disabled master preserves each child desktop preference") {
            restoredSettings?.features.fasterDesktopSwitching == false
                && restoredSettings?.features.numberShortcuts == true
                && restoredSettings?.features.controlArrows == false
                && restoredSettings?.features.trackpadSwipes == true
        }

        postFlagsChanged(flags: .maskCommand)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        let overlayOpened = waitFor(timeout: 8) { readState()["overlayVisible"] == "true" }

        if overlayOpened {
            for _ in 0..<nativeTransitionSpaces.desktopCount() {
                if readState()["selectedSpaceIndex"] == String(targetDesktop) { break }
                let before = readState()["selectedSpaceIndex"]
                let chord: CGEventFlags = [.maskCommand, .maskAlternate]
                postFlagsChanged(flags: chord)
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: chord)
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: chord)
                _ = waitFor { readState()["selectedSpaceIndex"] != before }
                postFlagsChanged(flags: .maskCommand)
            }
            for _ in 0..<60 {
                if selectedStageWindowID() == String(fixture.windowID) { break }
                let before = selectedStageWindowID()
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
                guard waitFor(timeout: 2, { selectedStageWindowID() != before }) else { break }
            }
        }
        let selectedFixture = selectedStageWindowID() == String(fixture.windowID)
        postFlagsChanged(flags: [])
        // The intermediate desktop shows for a whole slide on a hop-by-hop route, so sampling
        // every 10ms cannot miss it.
        var observedDesktops: [Int] = []
        let transitionDeadline = Date().addingTimeInterval(8)
        while Date() < transitionDeadline {
            if let current = nativeTransitionSpaces.currentDesktopIndex(),
               observedDesktops.last != current {
                observedDesktops.append(current)
            }
            if observedDesktops.last == targetDesktop { break }
            wait(0.01)
        }
        let nativeTransitionLanded = observedDesktops.last == targetDesktop
        let intermediateShown = observedDesktops.contains(intermediateDesktop)
        let nativeFocusLanded = waitFor(timeout: 5) {
            let focus = liveKeyboardFocus()
            return focus?.ownerPID == fixture.ownerPID && focus?.windowID == fixture.windowID
        }
        var nativeRequestReported = false
        var nativeShortcut: [String: String]?
        _ = waitFor(timeout: 10) {
            let reported = readEvents()
            nativeRequestReported = nativeRequestReported || reported.contains {
                $0["event"] == "system_desktop_switch_requested"
                    && $0["windowID"] == String(fixture.windowID)
            }
            nativeShortcut = nativeShortcut ?? reported.last {
                $0["event"] == "desktop_switch_native_shortcut_posted"
            }
            return nativeRequestReported && nativeShortcut != nil
        }
        let finalNativeFocus = liveKeyboardFocus()
        info("  System-duration transition: fixtureReady=\(nativeTransitionFixtureReady) "
            + "placed=\(fixturePlaced) sourceReady=\(nativeTransitionSourceReady) "
            + "appReady=\(nativeApplicationReady) "
            + "tracked=\(fixtureTracked) overlay=\(overlayOpened) "
            + "selected=\(selectedFixture) requested=\(nativeRequestReported) "
            + "landed=\(nativeTransitionLanded) focused=\(nativeFocusLanded) "
            + "observed=\(observedDesktops.map(String.init).joined(separator: "->")) "
            + "shortcut=\(nativeShortcut.map { "\($0)" } ?? "none") "
            + "desktop=\(nativeTransitionSpaces.currentDesktopIndex().map(String.init) ?? "none") "
            + "expected=\(fixture.ownerPID)/\(fixture.windowID) "
            + "actual=\(finalNativeFocus.map { "\($0.ownerPID)/\($0.windowID)" } ?? "none")")
        test("Command-Tab uses the system-style desktop transition when faster movement is off") {
            nativeTransitionFixtureReady && fixturePlaced && nativeTransitionSourceReady
                && nativeApplicationReady && fixtureTracked && overlayOpened
                && selectedFixture && nativeRequestReported && nativeTransitionLanded
                && nativeFocusLanded
        }
        test("A far Command-Tab switch never shows the desktop in between when faster movement is off") {
            nativeTransitionLanded && !intermediateShown && nativeShortcut != nil
        }

        _ = terminateDebutAndWait()
        nativeTransitionSpaces.moveWindow(windowID: fixture.windowID, toDesktop: originalDesktop)
        _ = waitFor {
            nativeTransitionSpaces.desktopIndex(forWindow: fixture.windowID) == originalDesktop
        }
        if nativeTransitionSpaces.currentDesktopIndex() != sourceDesktop {
            _ = nativeTransitionSpaces.switchToDesktop(index: sourceDesktop)
            _ = waitFor { nativeTransitionSpaces.currentDesktopIndex() == sourceDesktop }
        }
    } else {
        info("  System-duration transition fixture: desktops=\(nativeTransitionSpaces.desktopCount()) "
            + "pid=\(nativeTransitionFixturePID) ready=\(nativeTransitionFixtureReady) "
            + "current=\(nativeTransitionSpaces.currentDesktopIndex().map(String.init) ?? "none")")
        test("The disabled master preserves each child desktop preference") { false }
        test("Command-Tab uses the system-style desktop transition when faster movement is off") {
            false
        }
        test("A far Command-Tab switch never shows the desktop in between when faster movement is off") {
            false
        }
    }
    NSRunningApplication(processIdentifier: nativeTransitionFixturePID)?.terminate()
    if let nativeTransitionSettingsBackup {
        try? nativeTransitionSettingsBackup.write(to: settingsFile, options: .atomic)
    } else {
        try? FileManager.default.removeItem(at: settingsFile)
    }
}

/// Front-to-back order of `windowIDs` in the window server's list. Checked against a hit test
/// before it is trusted: the list is what stays readable while Debut's own panels cover a point.
func windowStackOrder(of windowIDs: Set<CGWindowID>, onScreenOnly: Bool) -> [CGWindowID] {
    let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly] : [.optionAll]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    return list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        .filter(windowIDs.contains)
}

/// The window drawn on top at `point`, by the window server's own hit test. Only the showing
/// desktop can be tested this way, which is why callers arrange frames to overlap first.
func windowDrawnOnTop(at point: CGPoint) -> CGWindowID? {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.2)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
          let hit else { return nil }
    if let id = windowIdentifier(of: hit) { return id }
    var windowRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &windowRef) == .success,
          let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else { return nil }
    return windowIdentifier(of: windowRef as! AXUIElement)
}

/// Seeding a destination's front process activates asynchronously, so one observed focus is
/// not an arrangement: front until it holds.
@MainActor
func frontUntilHeld(_ window: WindowInfo, using windows: AccessibilityWindowService) -> Bool {
    for _ in 0..<3 {
        _ = windows.frontWindow(windowID: window.windowID, ownerPID: window.ownerPID)
        if waitFor(timeout: 2, { liveKeyboardFocus()?.windowID == window.windowID }) {
            wait(0.3)
            if liveKeyboardFocus()?.windowID == window.windowID { return true }
        }
    }
    return false
}

func accessibilityElement(of window: WindowInfo) -> AXUIElement? {
    let application = AXUIElementCreateApplication(window.ownerPID)
    var windowsRef: CFTypeRef?
    AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
    return (windowsRef as? [AXUIElement])?.first { windowIdentifier(of: $0) == window.windowID }
}

func setFrame(of element: AXUIElement, to frame: CGRect) {
    var origin = frame.origin
    var size = frame.size
    if let value = AXValueCreate(.cgPoint, &origin) {
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }
    if let value = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
}

func writeFixtureImage(named name: String) -> URL {
    let url = URL(fileURLWithPath: "/tmp/debut-e2e-fixtures/\(name)")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 480,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 640, height: 480).fill()
    NSGraphicsContext.restoreGraphicsState()
    try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    return url
}

@MainActor
func scenario_prepared_arrival() {
    // --- A faster-off switch reveals the chosen window already on top. ---
    header("Faster-off arrival shows the chosen window already on top")
    let settingsBackup = try? Data(contentsOf: settingsFile)
    let spaces = SpaceService()
    let windows = AccessibilityWindowService()
    let originDesktop = 0
    let targetDesktop = 2
    let atOrigin = spaces.currentDesktopIndex() == originDesktop
        || (spaces.switchToDesktop(index: originDesktop)
            && waitFor { spaces.currentDesktopIndex() == originDesktop })
    let chosenURL = writeFixtureFile(named: "prepared-chosen.txt", contents: "Chosen\n")
    let siblingURL = writeFixtureFile(named: "prepared-sibling.txt", contents: "Sibling\n")
    let otherURL = writeFixtureImage(named: "prepared-other.png")
    let ownerPID = launchNewTextEditInstance(opening: [chosenURL, siblingURL])
    NSWorkspace.shared.open([otherURL],
                            withApplicationAt: URL(fileURLWithPath: "/System/Applications/Preview.app"),
                            configuration: NSWorkspace.OpenConfiguration())
    func fixture(_ matches: (WindowInfo) -> Bool) -> WindowInfo? {
        windows.listWindows().first(where: matches)
    }
    func chosenWindow() -> WindowInfo? {
        fixture { $0.ownerPID == ownerPID && $0.title.hasPrefix("prepared-chosen") }
    }
    func siblingWindow() -> WindowInfo? {
        fixture { $0.ownerPID == ownerPID && $0.title.hasPrefix("prepared-sibling") }
    }
    func otherWindow() -> WindowInfo? {
        fixture { $0.ownerBundleID == "com.apple.Preview" && $0.title.hasPrefix("prepared-other") }
    }
    _ = waitFor(timeout: 15) {
        chosenWindow() != nil && siblingWindow() != nil && otherWindow() != nil
    }
    var otherPID: pid_t?

    if atOrigin, spaces.desktopCount() > targetDesktop,
       let chosen = chosenWindow(), let sibling = siblingWindow(), let other = otherWindow() {
        otherPID = other.ownerPID
        let ids: Set<CGWindowID> = [chosen.windowID, sibling.windowID, other.windowID]
        // Identical frames, so one hit test answers which of the three is drawn on top.
        let frame = CGRect(x: 120, y: 120, width: 700, height: 480)
        let probePoint = CGPoint(x: 400, y: 360)
        for window in [chosen, sibling, other] {
            if let element = accessibilityElement(of: window) { setFrame(of: element, to: frame) }
        }
        for window in [chosen, sibling, other] {
            spaces.moveWindow(windowID: window.windowID, toDesktop: targetDesktop)
        }
        let placed = waitFor {
            ids.allSatisfy { spaces.desktopIndex(forWindow: $0) == targetDesktop }
        }
        let originWindow = windows.listWindows().first {
            !ids.contains($0.windowID) && spaces.desktopIndex(forWindow: $0.windowID) == originDesktop
        }
        func label(_ id: CGWindowID?) -> String {
            switch id {
            case chosen.windowID?: "chosen"
            case sibling.windowID?: "sibling"
            case other.windowID?: "other"
            case let id?:
                {
                    let entry = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id)
                        as? [[String: Any]])?.first ?? [:]
                    let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
                    return "foreign(\(id):\(entry[kCGWindowOwnerName as String] ?? "?")"
                        + "/L\(entry[kCGWindowLayer as String] ?? "?")"
                        + "/a\(entry[kCGWindowAlpha as String] ?? "?")"
                        + "/\(bounds["Width"] ?? 0)x\(bounds["Height"] ?? 0))"
                }()
            case nil: "none"
            }
        }
        func goTo(_ desktop: Int) -> Bool {
            spaces.currentDesktopIndex() == desktop
                || (spaces.switchToDesktop(index: desktop)
                    && waitFor { spaces.currentDesktopIndex() == desktop })
        }

        // Stacks the hidden target desktop: the chosen window under its sibling inside their app,
        // and another app in front of both, so an unprepared reveal shows the wrong app and the
        // wrong window. The hit test is the arrangement's only proof.
        func arrangeHiddenDesktop() -> String? {
            guard goTo(targetDesktop) else { return "visit" }
            guard frontUntilHeld(chosen, using: windows) else { return "chosen" }
            guard let siblingElement = accessibilityElement(of: sibling),
                  AXUIElementPerformAction(siblingElement, kAXRaiseAction as CFString) == .success
            else { return "sibling" }
            AXUIElementSetAttributeValue(siblingElement, kAXMainAttribute as CFString, kCFBooleanTrue)
            wait(0.3)
            // Fronting another app moves the keyboard without always reordering its window.
            guard frontUntilHeld(other, using: windows),
                  let otherElement = accessibilityElement(of: other),
                  AXUIElementPerformAction(otherElement, kAXRaiseAction as CFString) == .success
            else { return "other" }
            // The trace below reads the window list, which Debut's own invisible panels cannot
            // cover; the hit test is what the list has to agree with here first. One hit test
            // can come back empty while the raised app's Accessibility server is busy, so both
            // are awaited together.
            var drawn: CGWindowID?
            var listed: [CGWindowID] = []
            let arranged = waitFor(timeout: 5) {
                drawn = windowDrawnOnTop(at: probePoint)
                listed = windowStackOrder(of: ids, onScreenOnly: true)
                return drawn == other.windowID && listed == [other.windowID, sibling.windowID, chosen.windowID]
            }
            guard arranged else {
                return "drawn:\(label(drawn)) listed:" + listed.map { label($0) }.joined(separator: ">")
            }
            guard goTo(originDesktop) else { return "return" }
            if let originWindow, !frontUntilHeld(originWindow, using: windows) { return "origin" }
            return nil
        }

        var settings = (try? settingsStore.loadSettings()) ?? AppSettings()
        settings.features.workspaceIsolation = true
        settings.features.setFasterDesktopSwitching(false)
        // The indicator is Debut's own panel over the arrival, not a window of the desktop.
        settings.showsDesktopSwitchIndicator = false
        try? settingsStore.saveSettings(settings)
        clearDiagnosticFile()
        let ready = waitForDebutReady(launchDebut())
        let tracked = waitFor(timeout: 8) {
            let tokens = (readState()["windowIDsBySpace"] ?? "").split { $0 == ";" || $0 == "," }
            return ids.allSatisfy { tokens.contains(Substring(String($0))) }
        }
        // Arranged with Debut running, as in any session where the user has already been on
        // that desktop: that visit is when Debut can hold the windows' Accessibility elements.
        let arrangeFailure = arrangeHiddenDesktop()

        postFlagsChanged(flags: .maskCommand)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        let overlayOpened = waitFor(timeout: 8) { readState()["overlayVisible"] == "true" }
        if overlayOpened {
            for _ in 0..<spaces.desktopCount() {
                if readState()["selectedSpaceIndex"] == String(targetDesktop) { break }
                let before = readState()["selectedSpaceIndex"]
                let chord: CGEventFlags = [.maskCommand, .maskAlternate]
                postFlagsChanged(flags: chord)
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: chord)
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: chord)
                _ = waitFor { readState()["selectedSpaceIndex"] != before }
                postFlagsChanged(flags: .maskCommand)
            }
            for _ in 0..<60 {
                if selectedStageWindowID() == String(chosen.windowID) { break }
                let before = selectedStageWindowID()
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
                guard waitFor(timeout: 2, { selectedStageWindowID() != before }) else { break }
            }
        }
        let selected = selectedStageWindowID() == String(chosen.windowID)
        postFlagsChanged(flags: [])

        // Every change in which fixture window is on top on screen, from release until a second
        // after arrival. Anything raised only after arrival leaves the window it replaced at the
        // head of this trace.
        var topTrace: [String] = []
        var landedAt: Date?
        let releasedAt = Date()
        while Date().timeIntervalSince(releasedAt) < 8 {
            if landedAt == nil, spaces.currentDesktopIndex() == targetDesktop { landedAt = Date() }
            if let top = windowStackOrder(of: ids, onScreenOnly: true).first {
                let name = label(top)
                if topTrace.last?.hasPrefix(name + "@") != true {
                    topTrace.append(name + "@\(Int(Date().timeIntervalSince(releasedAt) * 1000))ms")
                }
            }
            if let landedAt, Date().timeIntervalSince(landedAt) > 1 { break }
            wait(0.002)
        }
        let focusHeld = waitFor(timeout: 3) {
            liveKeyboardFocus()?.windowID == chosen.windowID
        } && { wait(0.3); return liveKeyboardFocus()?.windowID == chosen.windowID }()
        let seeded = readEvents().last { $0["event"] == "space_front_process_seeded" }
        let raisedEarly = readEvents().last { $0["event"] == "space_window_raised_before_reveal" }
        info("  Prepared arrival: placed=\(placed) arrangeFailed=\(arrangeFailure ?? "none") "
            + "ready=\(ready) tracked=\(tracked) overlay=\(overlayOpened) selected=\(selected) "
            + "landed=\(landedAt != nil) topTrace=\(topTrace.joined(separator: ">")) "
            + "focusHeld=\(focusHeld) seeded=\(seeded?["accepted"] ?? "none") "
            + "raisedEarly=\(raisedEarly?["accepted"] ?? "none")")
        test("A faster-off Command-Tab reveals the chosen window already on top") {
            placed && arrangeFailure == nil && ready && tracked && overlayOpened && selected
                && landedAt != nil && topTrace.count == 1 && topTrace[0].hasPrefix("chosen@")
                && focusHeld
        }

        _ = terminateDebutAndWait()
        _ = goTo(originDesktop)
    } else {
        info("  Prepared arrival fixture: atOrigin=\(atOrigin) desktops=\(spaces.desktopCount()) "
            + "owner=\(ownerPID) other=\(otherWindow().map { "\($0.windowID)" } ?? "none")")
        test("A faster-off Command-Tab reveals the chosen window already on top") { false }
    }
    NSRunningApplication(processIdentifier: ownerPID)?.terminate()
    if let otherPID { NSRunningApplication(processIdentifier: otherPID)?.terminate() }
    if let settingsBackup {
        try? settingsBackup.write(to: settingsFile, options: .atomic)
    } else {
        try? FileManager.default.removeItem(at: settingsFile)
    }
}

@MainActor
func scenario_native_retarget() {
    // --- A second faster-off switch while the first transition is still running. ---
    header("A switch requested during a faster-off transition still lands")
    let settingsBackup = try? Data(contentsOf: settingsFile)
    let spaces = SpaceService()
    let windows = AccessibilityWindowService()
    func goTo(_ desktop: Int) -> Bool {
        spaces.currentDesktopIndex() == desktop
            || (spaces.switchToDesktop(index: desktop) && waitFor { spaces.currentDesktopIndex() == desktop })
    }
    let atOrigin = goTo(0)
    let firstURL = writeFixtureFile(named: "retarget-first.txt", contents: "First target\n")
    let secondURL = writeFixtureFile(named: "retarget-second.txt", contents: "Second target\n")
    let firstPID = launchNewTextEditInstance(opening: [firstURL])
    let secondPID = launchNewTextEditInstance(opening: [secondURL])
    func window(_ pid: pid_t) -> WindowInfo? { windows.listWindows().first { $0.ownerPID == pid } }
    _ = waitFor(timeout: 15) { window(firstPID) != nil && window(secondPID) != nil }

    if atOrigin, spaces.desktopCount() >= 3, let first = window(firstPID), let second = window(secondPID),
       let origin = windows.listWindows().first(where: {
           $0.ownerPID != firstPID && $0.ownerPID != secondPID
               && spaces.desktopIndex(forWindow: $0.windowID) == 0
       }) {
        spaces.moveWindow(windowID: first.windowID, toDesktop: 1)
        spaces.moveWindow(windowID: second.windowID, toDesktop: 2)
        let placed = waitFor {
            spaces.desktopIndex(forWindow: first.windowID) == 1
                && spaces.desktopIndex(forWindow: second.windowID) == 2
        }
        var settings = (try? settingsStore.loadSettings()) ?? AppSettings()
        settings.features.workspaceIsolation = true
        settings.features.optionTab = true
        settings.features.setFasterDesktopSwitching(false)
        try? settingsStore.saveSettings(settings)
        clearDiagnosticFile()
        let ready = waitForDebutReady(launchDebut())
        // Most recent last: the second target, then the first, then a window on the origin, so one
        // Tab selects the first target and two select the second. The recent-window order does
        // not change until a switch lands, so the second selection still counts from the origin.
        // Names the first step that failed, since a failure leaves the run on that step's desktop.
        func order() -> String? {
            for (desktop, window, name) in [(2, second, "second"), (1, first, "first"), (0, origin, "origin")] {
                guard goTo(desktop) else {
                    return "visit\(desktop):\(spaces.currentDesktopIndex().map(String.init) ?? "none")"
                }
                guard frontUntilHeld(window, using: windows) else {
                    let focus = liveKeyboardFocus()
                    return "\(name):focus=\(focus.map { "\($0.ownerPID)/\($0.windowID)" } ?? "none")"
                        + " desktop=\(spaces.desktopIndex(forWindow: window.windowID).map(String.init) ?? "none")"
                }
            }
            return nil
        }
        let orderFailure = order()
        let ordered = orderFailure == nil
        wait(0.5)

        func select(tabs: Int) {
            postFlagsChanged(flags: .maskAlternate)
            for _ in 0..<tabs {
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskAlternate)
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskAlternate)
            }
            postFlagsChanged(flags: [])
        }
        let start = Date()
        select(tabs: 1)
        wait(0.06)
        select(tabs: 2)
        var observed: [String] = []
        while Date().timeIntervalSince(start) < 5 {
            if let current = spaces.currentDesktopIndex(), observed.last?.hasPrefix("\(current)@") != true {
                observed.append("\(current)@\(Int(Date().timeIntervalSince(start) * 1000))")
            }
            if spaces.currentDesktopIndex() == 2, liveKeyboardFocus()?.windowID == second.windowID { break }
            wait(0.005)
        }
        let landed = spaces.currentDesktopIndex() == 2
        let focused = liveKeyboardFocus()?.windowID == second.windowID
        let committed = readEvents().filter { $0["event"] == "overlay_committed" }
            .compactMap { $0["targetSpace"] }
        let commits = committed.joined(separator: ",")
        let committedBothTargets = committed.count == 2
            && committed[0].hasSuffix("Space 2") && committed[1].hasSuffix("Space 3")
        info("  Native retarget: placed=\(placed) ready=\(ready) ordered=\(orderFailure ?? "true") commits=\(commits) "
            + "observed=\(observed.joined(separator: ">")) landed=\(landed) focused=\(focused)")
        test("A faster-off switch requested mid-transition lands on its own desktop") {
            placed && ready && ordered && committedBothTargets && landed && focused
        }
        _ = terminateDebutAndWait()
        _ = goTo(0)
    } else {
        info("  Native retarget fixture: atOrigin=\(atOrigin) desktops=\(spaces.desktopCount())")
        test("A faster-off switch requested mid-transition lands on its own desktop") { false }
    }
    NSRunningApplication(processIdentifier: firstPID)?.terminate()
    NSRunningApplication(processIdentifier: secondPID)?.terminate()
    if let settingsBackup {
        try? settingsBackup.write(to: settingsFile, options: .atomic)
    } else {
        try? FileManager.default.removeItem(at: settingsFile)
    }
}

@MainActor
func currentOnboardingTarget() -> [String: String]? {
    readEvents().last { $0["event"] == "onboarding_target_created" }
}

@MainActor
func onboardingButton(_ title: String, role wantedRole: String = kAXButtonRole) -> AXUIElement? {
    guard let application = onboardingApplication else { return nil }
    var visited = Set<CFHashCode>()
    func find(_ element: AXUIElement) -> AXUIElement? {
        guard visited.insert(CFHash(element)).inserted else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        if role as? String == wantedRole {
            if wantedRole == kAXSliderRole { return element }
            // A switch-style Toggle exposes its label as a child static text, not as its own
            // AXTitle, so a title-only match never finds one. Match the identifier as well.
            for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute] {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                if value as? String == title { return element }
            }
        }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        for child in children as? [AXUIElement] ?? [] {
            if let result = find(child) { return result }
        }
        return nil
    }
    return find(AXUIElementCreateApplication(application.processIdentifier))
}

@MainActor
func onboardingFrame(_ element: AXUIElement) -> CGRect? {
    var positionRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
        element, kAXPositionAttribute as CFString, &positionRef
    ) == .success,
        AXUIElementCopyAttributeValue(
            element, kAXSizeAttribute as CFString, &sizeRef
        ) == .success,
        let positionRef, let sizeRef,
        CFGetTypeID(positionRef) == AXValueGetTypeID(),
        CFGetTypeID(sizeRef) == AXValueGetTypeID()
    else { return nil }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &position),
          AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: position, size: size)
}

@MainActor
func onboardingControls(role wantedRole: String) -> [String] {
    guard let application = onboardingApplication else { return [] }
    var visited = Set<CFHashCode>()
    var found: [String] = []
    func visit(_ element: AXUIElement) {
        guard visited.insert(CFHash(element)).inserted else { return }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        if role as? String == wantedRole {
            let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute].map {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(element, $0 as CFString, &value)
                return value as? String ?? ""
            }
            found.append(names.joined(separator: "/"))
        }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        for child in children as? [AXUIElement] ?? [] { visit(child) }
    }
    visit(AXUIElementCreateApplication(application.processIdentifier))
    return found
}

// A page transition publishes the next page's controls a moment after the previous press returns,
// and a slow host can show an empty accessibility tree meanwhile; one immediate lookup misses a
// control the failure listing then finds (KHA-935). Absence checks keep using onboardingButton.
@MainActor
func awaitOnboardingButton(_ title: String, role: String = kAXButtonRole) -> AXUIElement? {
    var found: AXUIElement?
    _ = waitFor(timeout: 3) {
        found = onboardingButton(title, role: role)
        return found != nil
    }
    return found
}

@MainActor
func onboardingPress(_ title: String, role: String = kAXButtonRole) -> Bool {
    guard let button = awaitOnboardingButton(title, role: role) else {
        info("no \(role) matching \(title); available: \(onboardingControls(role: role))")
        return false
    }
    let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
    wait(0.3)
    // SwiftUI can replace the pressed control before AX finishes servicing the request. The
    // action has been delivered in that case, but AX reports cannotComplete for the vanished
    // element. Every caller still verifies the resulting page or persisted setting.
    return result == .success || result == .cannotComplete
}

@MainActor
func onboardingPressUniqueControl(role wantedRole: String) -> Bool {
    guard let application = onboardingApplication else { return false }
    var controls: [AXUIElement] = []
    func collect() {
        var visited = Set<CFHashCode>()
        controls = []
        func visit(_ element: AXUIElement) {
            guard visited.insert(CFHash(element)).inserted else { return }
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            if role as? String == wantedRole { controls.append(element) }
            var children: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
            for child in children as? [AXUIElement] ?? [] { visit(child) }
        }
        visit(AXUIElementCreateApplication(application.processIdentifier))
    }
    // A saved setting rebuilds the page's controls, so one look can land mid-rebuild.
    _ = waitFor {
        collect()
        return controls.count == 1
    }
    guard controls.count == 1, let control = controls.first else {
        info("  Expected one \(wantedRole), found \(controls.count): \(onboardingControls(role: wantedRole))")
        return false
    }
    let result = AXUIElementPerformAction(control, kAXPressAction as CFString)
    wait(0.3)
    return result == .success || result == .cannotComplete
}

func loadOnboardingSettings() -> AppSettings? {
    guard let data = try? Data(contentsOf: settingsFile) else { return nil }
    return try? JSONDecoder().decode(AppSettings.self, from: data)
}

@MainActor
func onboardingSetDuration(_ duration: TimeInterval) -> Bool {
    guard let current = loadOnboardingSettings()?.spaceSwitchDuration else { return false }
    guard let slider = onboardingButton("", role: kAXSliderRole),
          let frame = onboardingFrame(slider) else { return false }
    let minimum = AppSettings.minimumSpaceSwitchDuration
    let maximum = AppSettings.maximumSpaceSwitchDuration
    let range = maximum - minimum
    let inset = min(frame.height / 2, frame.width * 0.1)
    let trackStart = frame.minX + inset
    let trackWidth = frame.width - inset * 2
    guard range > 0, trackWidth > 0 else { return false }

    // AX exposes this SwiftUI Slider as an AXSlider but returns unsupportedAction for
    // increment/decrement in the VM. Click its native track, then correct for the track's
    // exact endpoints using the value the app persisted after the event.
    var clickX = trackStart + ((duration - minimum) / range) * trackWidth
    for _ in 0..<4 {
        let previous = loadOnboardingSettings()?.spaceSwitchDuration ?? current
        postHIDMouseClick(at: CGPoint(x: clickX, y: frame.midY))
        guard waitFor(timeout: 2, {
            loadOnboardingSettings()?.spaceSwitchDuration != previous
                || abs((loadOnboardingSettings()?.spaceSwitchDuration ?? -1) - duration) < 0.0001
        }), let saved = loadOnboardingSettings()?.spaceSwitchDuration else {
            info("  Setup slider click did not save a duration at \(frame)")
            return false
        }
        if abs(saved - duration) < 0.0001 {
            info("  Setup slider: requested=\(duration), saved=\(saved)")
            return true
        }
        clickX += ((duration - saved) / range) * trackWidth
    }
    info("  Setup slider did not reach \(duration); saved=\(String(describing: loadOnboardingSettings()?.spaceSwitchDuration))")
    return false
}

@MainActor
func verifySetupDurationPersistence() -> Bool {
    guard onboardingSetDuration(0.23),
          waitFor({ abs((loadOnboardingSettings()?.spaceSwitchDuration ?? -1) - 0.23) < 0.0001 }),
          waitFor({ onboardingControls(role: kAXCheckBoxRole).contains { $0.contains("onboarding-faster-desktop-switching") } }),
          onboardingPressUniqueControl(role: kAXCheckBoxRole) else { return false }
    var enabled: CFTypeRef?
    guard let disabledSlider = onboardingButton("", role: kAXSliderRole) else { return false }
    AXUIElementCopyAttributeValue(disabledSlider, kAXEnabledAttribute as CFString, &enabled)
    guard enabled as? Bool == false, abs((loadOnboardingSettings()?.spaceSwitchDuration ?? -1) - 0.23) < 0.0001,
          onboardingPress("Continue"), onboardingPress("Back"),
          onboardingContains("230 ms"),
          // Returning to the page rebuilds its controls; the label can be exposed before the
          // toggle is, as on macOS 27 (KHA-1118).
          waitFor({ onboardingControls(role: kAXCheckBoxRole).contains { $0.contains("onboarding-faster-desktop-switching") } }),
          onboardingPressUniqueControl(role: kAXCheckBoxRole) else { return false }
    let windows = AccessibilityWindowService()
    guard let setup = windows.listWindows().first(where: {
        $0.ownerPID == onboardingApplication?.processIdentifier && $0.title == "Welcome to Debut"
    }), windows.closeWindow(windowID: setup.windowID),
          waitFor({ onboardingButton("Continue") == nil }),
          let previous = onboardingApplication else { return false }
    previous.terminate()
    guard waitFor({ previous.isTerminated }) else { return false }
    onboardingApplication = launchDebut(arguments: ["--show-onboarding"])
    guard waitForDebutReady(onboardingApplication),
          waitFor({ onboardingContains("230 ms") }),
          let reopened = onboardingButton("", role: kAXSliderRole) else { return false }
    AXUIElementCopyAttributeValue(reopened, kAXEnabledAttribute as CFString, &enabled)
    guard enabled as? Bool == true,
          onboardingSetDuration(0) else { return false }
    return waitFor { loadOnboardingSettings()?.spaceSwitchDuration == 0 }
}

@MainActor
func onboardingGetStartedEnabled() -> Bool {
    guard let button = awaitOnboardingButton("Get started") else { return false }
    var enabled: CFTypeRef?
    AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled)
    return enabled as? Bool == true
}

@MainActor
func onboardingContinueEnabled() -> Bool {
    guard let button = awaitOnboardingButton("Continue") else { return false }
    var enabled: CFTypeRef?
    AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled)
    return enabled as? Bool == true
}

@MainActor
func onboardingContains(_ text: String) -> Bool {
    guard let application = onboardingApplication else { return false }
    return accessibilityStrings(for: application.processIdentifier).contains { $0.contains(text) }
}

@MainActor
func scenario_onboarding_journey() {
    // --- 13. First-launch onboarding (forced, without changing user defaults) ---
    header("13. First-launch onboarding")

    // Start the first-use audit with a settled compositor, after the preceding drag/switch fixtures.
    let resetOnboardingDock = Process()
    resetOnboardingDock.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    resetOnboardingDock.arguments = ["Dock"]
    try? resetOnboardingDock.run()
    resetOnboardingDock.waitUntilExit()
    wait(3)

    clearOnboardingProgress()
    clearDiagnosticFile()
    onboardingApplication = launchDebut(arguments: ["--show-onboarding"])
    let onboardingApplicationReady = waitForDebutReady(onboardingApplication)
    if let onboardingApplication {
        _ = onboardingApplication.activate(options: [.activateAllWindows])
        _ = waitFor {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
                == onboardingApplication.processIdentifier
        }
    }
    let onboardingWindowTitles = onboardingApplication.map {
        visibleWindowTitles(for: $0.processIdentifier)
    } ?? []
    info("Visible Debut windows: \(onboardingWindowTitles)")
    _ = takeScreenshot("11_onboarding_welcome")

    test("Forced first launch presents the onboarding window") {
        guard onboardingApplicationReady else { return false }
        for _ in 0..<20 {
            let onboardingShown = readEvents().contains {
                $0["event"] == "onboarding_shown" && $0["forced"] == "true"
            }
            if onboardingShown || onboardingWindowTitles.contains("Debut Tutorial") {
                return true
            }
            wait(0.1)
        }
        return false
    }

    // A tutorial must land on its named window and requested real desktop, not merely open an overlay.
    @MainActor
    func selectedOnboardingWindowID() -> String? {
        selectedStageWindowID()
    }
    @MainActor
    func performOnboardingExercise(_ practice: OnboardingPractice) -> Bool {
        let title: String = switch practice {
        case .workspace: SpaceService().userDesktops().count == 1 ? "Window previews" : "Desktop switching"
        case .desktop: "Move a window"
        case .moveWindow: "Window previews"
        case .allWindows: "Tutorial complete"
        }
        guard waitFor(timeout: 8, { currentOnboardingTarget()?["title"] == title }),
              let target = currentOnboardingTarget(), let id = target["windowID"],
              let destination = Int(target["destinationDesktop"] ?? "") else {
            info("  Missing tutorial destination for \(practice): \(String(describing: currentOnboardingTarget()))")
            return false
        }
        let flags: CGEventFlags = practice == .allWindows ? .maskAlternate : .maskCommand
        let previousPresentation = readEvents().last { $0["event"] == "overlay_presentation_completed" }?["traceID"]
        postFlagsChanged(flags: flags)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: flags)
        guard waitFor(timeout: 15, {
            guard overlayWindowIsOnScreen(),
                  let trace = readEvents().last(where: { $0["event"] == "overlay_presentation_completed" })?["traceID"] else { return false }
            return trace != previousPresentation
        }) else { postFlagsChanged(flags: []); return false }
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: flags)
        guard overlayWindowIsOnScreen() else { postFlagsChanged(flags: []); return false }
        let shownIDs = Set((readState()["windowIDsBySpace"] ?? "").split { $0 == ";" || $0 == "," }.map(String.init))
        let allowedIDs = Set([id, target["lessonWindowID"] ?? ""])
        guard readState()["tutorialOverlay"] == "true", shownIDs == allowedIDs,
              let action = readState()["tutorialCoachAction"], !action.isEmpty, onboardingContains(action) else {
            info("  Tutorial isolation or visible coach failed: shown=\(shownIDs) allowed=\(allowedIDs), state=\(readState())")
            postFlagsChanged(flags: []); return false
        }
        _ = takeScreenshot("onboarding_\(practice)_coach_start")
        if practice == .moveWindow {
            let origin = readState()["selectedSpaceIndex"]
            let chord: CGEventFlags = [.maskCommand, .maskAlternate]
            postFlagsChanged(flags: chord)
            postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: chord)
            postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: chord)
            guard waitFor(timeout: 15, { readState()["selectedSpaceIndex"] == String(destination)
                && (readState()["tutorialCoachAction"] ?? "").contains("Hold Option") }) else {
                postFlagsChanged(flags: []); return false
            }
            _ = takeScreenshot("onboarding_move_empty_desktop_recovery")
            postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: chord)
            postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: chord)
            guard waitFor(timeout: 15, { readState()["selectedSpaceIndex"] == origin }) else {
                postFlagsChanged(flags: []); return false
            }
            postFlagsChanged(flags: .maskCommand)
        }
        if practice == .desktop {
            for _ in 0..<10 {
                if readState()["selectedSpaceIndex"] == String(destination) { break }
                let previousDesktop = readState()["selectedSpaceIndex"]
                postFlagsChanged(flags: [.maskCommand, .maskAlternate])
                postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand, .maskAlternate])
                postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand, .maskAlternate])
                guard waitFor(timeout: 15, { readState()["selectedSpaceIndex"] != previousDesktop }) else {
                    postFlagsChanged(flags: []); return false
                }
            }
            postFlagsChanged(flags: .maskCommand)
        }
        for _ in 0..<60 {
            if selectedOnboardingWindowID() == id { break }
            let previousSelection = selectedOnboardingWindowID()
            postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: flags)
            postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: flags)
            // Wait for the visible result of each press. Fixed delays can queue many Tabs
            // while the first overlay warms up, then overshoot the intended destination.
            guard waitFor(timeout: 15, { selectedOnboardingWindowID() != previousSelection }) else {
                postFlagsChanged(flags: []); return false
            }
        }
        let selected = selectedOnboardingWindowID() == id
        _ = takeScreenshot("onboarding_\(practice)_selection")
        if selected && practice == .moveWindow {
            let origin = Int(readState()["selectedSpaceIndex"] ?? "") ?? 0
            let arrow = destination > origin ? kVK_DownArrow : kVK_UpArrow
            postKeyDown(keyCode: CGKeyCode(arrow), flags: flags)
            postKeyUp(keyCode: CGKeyCode(arrow), flags: flags)
            guard waitFor({ (readState()["tutorialCoachAction"] ?? "").contains("Release Command") }) else {
                postFlagsChanged(flags: []); return false
            }
            _ = takeScreenshot("onboarding_move_coach_release")
        }
        postFlagsChanged(flags: [])
        let verified = selected && waitFor(timeout: 8) {
            readEvents().contains { $0["event"] == "onboarding_practice_verified" && $0["windowID"] == id }
        }
        if !verified { info("  Tutorial \(practice) failed: selected=\(selected) target=\(id), state=\(readState())") }
        guard verified && SpaceService().currentDesktopIndex() == destination else { return false }
        // Capture the next lesson only after its named destination is ready, so evidence
        // shows the instructions a learner follows rather than a transient loading state.
        return waitFor(timeout: 8) {
            switch practice {
            case .workspace:
                if SpaceService().userDesktops().count == 1 {
                    return currentOnboardingTarget()?["title"] == "Tutorial complete" && onboardingContains("Hold Option and press Tab")
                }
                return currentOnboardingTarget()?["title"] == "Move a window" && onboardingContains("Hold Command and press Tab")
            case .desktop: return currentOnboardingTarget()?["title"] == "Window previews" && onboardingContains("Hold Command and press Tab")
            case .moveWindow: return currentOnboardingTarget()?["title"] == "Tutorial complete" && onboardingContains("Hold Option and press Tab")
            case .allWindows: return onboardingContains("Tutorial complete")
            }
        }
    }

    // Walk the actual controls. A welcome-window screenshot alone cannot prove onboarding works.


    // Names every control of a role so a lookup failure reports what was actually on the page.



    @MainActor
    func onboardingPressUntil(
        _ title: String,
        attempts: Int = 3,
        timeout: TimeInterval = 2,
        _ completed: () -> Bool
    ) -> Bool {
        if completed() { return true }
        for _ in 0..<attempts {
            _ = onboardingPress(title)
            if waitFor(timeout: timeout, completed) { return true }
            // SwiftUI may replace the target control while AX is dispatching the action. Bring the
            // app back before re-reading its current accessibility tree for the retry.
            if let onboardingApplication {
                _ = onboardingApplication.activate(options: [.activateAllWindows])
            }
            wait(0.2)
        }
        return false
    }

    @MainActor
    /// Chooses a Debut menu item until `completed` holds. A posted click is not an outcome: one
    /// that never landed used to pass here and fail the next check silently (KHA-1108).
    func onboardingMainMenuPress(_ title: String, until completed: () -> Bool) -> Bool {
        guard let application = onboardingApplication else {
            info("  Menu \(title): no onboarding application")
            return false
        }
        let appElement = AXUIElementCreateApplication(application.processIdentifier)

        func find(_ element: AXUIElement, role wantedRole: String, title: String) -> AXUIElement? {
            var roleRef: CFTypeRef?
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
            if roleRef as? String == wantedRole, titleRef as? String == title { return element }
            var childrenRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef)
            for child in childrenRef as? [AXUIElement] ?? [] {
                if let match = find(child, role: wantedRole, title: title) { return match }
            }
            return nil
        }

        func frame(of element: AXUIElement) -> CGRect? {
            var positionRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                element, kAXPositionAttribute as CFString, &positionRef
            ) == .success,
                AXUIElementCopyAttributeValue(
                    element, kAXSizeAttribute as CFString, &sizeRef
                ) == .success,
                let positionRef, let sizeRef,
                CFGetTypeID(positionRef) == AXValueGetTypeID(),
                CFGetTypeID(sizeRef) == AXValueGetTypeID()
            else { return nil }
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &position),
                  AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
            else { return nil }
            return CGRect(origin: position, size: size)
        }

        func readMenuBar() -> AXUIElement? {
            var menuBarRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                appElement,
                kAXMenuBarAttribute as CFString,
                &menuBarRef
            ) == .success, let menuBarRef else { return nil }
            return (menuBarRef as! AXUIElement)
        }

        // Drive the real menu with HID pointer events. AXPress intermittently reports success without
        // invoking AppKit menu actions in the virtualized session, while HID clicks follow the same
        // path as a user. Re-read the opened menu subtree so a closed menu's cached AX item cannot
        // supply a stale frame.
        var failures: [String] = []
        for _ in 0..<3 {
            postKeyDown(keyCode: CGKeyCode(kVK_Escape))
            postKeyUp(keyCode: CGKeyCode(kVK_Escape))
            _ = application.activate(options: [.activateAllWindows])
            guard waitFor({
                NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier
            }) else {
                failures.append("front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
                continue
            }
            var appMenuFrame: CGRect?
            guard waitFor(timeout: 2, {
                appMenuFrame = readMenuBar()
                    .flatMap { find($0, role: kAXMenuBarItemRole, title: "Debut") }
                    .flatMap(frame(of:))
                return appMenuFrame != nil
            }), let appMenuFrame else {
                failures.append("menu bar")
                continue
            }
            postHIDMouseClick(at: CGPoint(x: appMenuFrame.midX, y: appMenuFrame.midY))
            var itemFrame: CGRect?
            guard waitFor(timeout: 2, {
                itemFrame = readMenuBar()
                    .flatMap { find($0, role: kAXMenuBarItemRole, title: "Debut") }
                    .flatMap { find($0, role: kAXMenuItemRole, title: title) }
                    .flatMap(frame(of:))
                return itemFrame != nil
            }), let itemFrame else {
                failures.append("item")
                continue
            }
            postHIDMouseClick(at: CGPoint(x: itemFrame.midX, y: itemFrame.midY))
            if waitFor(completed) { return true }
            failures.append("outcome")
        }
        info("  Menu \(title) never took effect: \(failures.joined(separator: ", "))")
        return false
    }




    @MainActor
    func returnToOnboarding() {
        guard let application = onboardingApplication else { return }
        _ = application.activate(options: [.activateAllWindows])
        wait(0.5)
    }

    test("Welcome combines the pitch with required and optional permissions") {
        onboardingContains("Turns the macOS Command-Tab switcher into a workspace manager")
            && onboardingContains("Accessibility") && onboardingContains("Screen Recording")
            && onboardingContains("Required") && onboardingContains("Optional")
    }
    test("Command-Tab setup continues without practice and persists its toggle") {
        guard onboardingPress("Get started"), onboardingContinueEnabled(), currentOnboardingTarget() == nil,
              !onboardingContains("Unlock more with multiple desktops"),
              onboardingPress("onboarding-command-tab", role: kAXCheckBoxRole) else { return false }
        let disabled = waitFor { loadOnboardingSettings()?.features.workspaceIsolation == false }
        return disabled && onboardingPress("onboarding-command-tab", role: kAXCheckBoxRole)
    }
    _ = takeScreenshot("11_setup_command_tab")
    test("Option-Tab setup exposes an independent switch") {
        guard onboardingPress("Continue"), onboardingContinueEnabled(),
              onboardingPress("onboarding-option-tab", role: kAXCheckBoxRole) else { return false }
        let disabled = waitFor { loadOnboardingSettings()?.features.optionTab == false }
        return disabled && loadOnboardingSettings()?.features.workspaceIsolation == true
            && onboardingPress("onboarding-option-tab", role: kAXCheckBoxRole)
    }
    _ = takeScreenshot("11_setup_option_tab")
    test("Faster desktop setup preserves method choices when toggling its master") {
        guard onboardingPress("Continue"), onboardingContains("Enable faster desktop switching"),
              onboardingButton("", role: kAXSliderRole) != nil,
              let before = loadOnboardingSettings(),
              onboardingPress("onboarding-faster-desktop-switching", role: kAXCheckBoxRole) else { return false }
        let changed = waitFor { loadOnboardingSettings()?.features.fasterDesktopSwitching != before.features.fasterDesktopSwitching }
        guard let after = loadOnboardingSettings() else { return false }
        return changed && before.features.numberShortcuts == after.features.numberShortcuts
            && before.features.controlArrows == after.features.controlArrows
            && before.features.trackpadSwipes == after.features.trackpadSwipes
            && before.spaceSwitchDuration == after.spaceSwitchDuration
            && onboardingPress("onboarding-faster-desktop-switching", role: kAXCheckBoxRole)
    }
    test("Setup duration saves immediately and survives disabling, navigation, and reopening") {
        verifySetupDurationPersistence()
    }
    test("Setup comparison can be paused and resumed") {
        onboardingPress("Pause comparison") && onboardingButton("Play comparison") != nil
            && onboardingPress("Play comparison") && onboardingButton("Pause comparison") != nil
    }
    _ = takeScreenshot("11_setup_speed")
    test("The optional tutorial starts only after setup completes") {
        guard onboardingPress("Continue"), onboardingContains("You’re ready"),
              onboardingButton("Open Settings") != nil, onboardingButton("Start using Debut") != nil,
              onboardingPress("Start tutorial") else { return false }
        return waitFor {
            readEvents().contains { $0["event"] == "onboarding_completed" }
                && onboardingContains("Switch windows on this desktop")
                && currentOnboardingTarget()?["title"] == "Desktop switching"
        } && !onboardingContinueEnabled()
    }
    _ = takeScreenshot("11_onboarding_windows")
    test("Restart replaces the temporary target without advancing the lesson") {
        let old = currentOnboardingTarget()?["windowID"]
        return onboardingPressUntil("Restart exercise") { currentOnboardingTarget()?["windowID"] != old }
            && onboardingContains("Switch windows on this desktop")
    }
    test("Opening the target without a shortcut does not advance and offers a return route") {
        guard let id = currentOnboardingTarget()?["windowID"].flatMap(UInt32.init),
              let app = onboardingApplication else { return false }
        let service = AccessibilityWindowService()
        _ = service.frontWindow(windowID: id, ownerPID: app.processIdentifier)
        _ = service.raiseWindow(windowID: id)
        wait(0.5)
        let unchanged = !readEvents().contains { $0["event"] == "onboarding_practice_verified" && $0["windowID"] == String(id) }
        let lessonID = currentOnboardingTarget()?["lessonWindowID"]
        return unchanged && onboardingPressUntil("Return to tutorial") {
            onboardingContains("Switch windows on this desktop")
                && liveKeyboardFocus().map { String($0.windowID) } == lessonID
        }
    }
    test("Closing the target explains recovery and restart creates another window") {
        guard let id = currentOnboardingTarget()?["windowID"].flatMap(UInt32.init) else { return false }
        guard AccessibilityWindowService().closeWindow(windowID: id) else { return false }
        return waitFor { onboardingContains("next lesson window was closed") }
            && onboardingPressUntil("Restart exercise") {
                currentOnboardingTarget()?["windowID"] != String(id)
            }
    }
    test("Closing the tutorial cleans up both windows and the menu resumes it") {
        guard let target = currentOnboardingTarget(),
              let lessonID = target["lessonWindowID"].flatMap(UInt32.init),
              let targetID = target["windowID"].flatMap(UInt32.init),
              AccessibilityWindowService().closeWindow(windowID: lessonID) else { return false }
        guard waitFor({
            let liveIDs = Set(AccessibilityWindowService().listWindows().map(\.windowID))
            return !liveIDs.contains(lessonID) && !liveIDs.contains(targetID)
        }) else {
            info("  Tutorial close left windows: \(AccessibilityWindowService().listWindows().map(\.windowID))")
            return false
        }
        return onboardingMainMenuPress("Tutorial...") {
            currentOnboardingTarget()?["lessonWindowID"] != String(lessonID)
                && onboardingContains("Hold Command and press Tab")
        }
    }
    test("Cancelling the switcher cannot complete an exercise") {
        postFlagsChanged(flags: .maskCommand)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        wait(0.7)
        let visible = overlayWindowIsOnScreen()
        let titleVisible = onboardingContains("Desktop switching") && onboardingContains("Debut Tutorial")
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
        postFlagsChanged(flags: [])
        wait(0.5)
        return visible && titleVisible && onboardingContains("Switch windows on this desktop")
    }
    test("Switching from another app during onboarding uses the ordinary switcher") {
        let service = AccessibilityWindowService()
        let spaces = SpaceService()
        var otherCandidates = service.listWindows().filter {
            $0.ownerBundleID == "com.apple.TextEdit" && spaces.desktopIndex(forWindow: $0.windowID) != nil
        }
        if otherCandidates.isEmpty {
            let fixture = writeFixtureFile(
                named: "onboarding-ordinary.txt",
                contents: "Debut onboarding ordinary switcher fixture\n"
            )
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-a", "TextEdit", fixture.path]
            try? open.run()
            open.waitUntilExit()
            _ = waitFor(timeout: 15) {
                otherCandidates = service.listWindows().filter {
                    $0.ownerBundleID == "com.apple.TextEdit"
                        && spaces.desktopIndex(forWindow: $0.windowID) != nil
                }
                return !otherCandidates.isEmpty
            }
        }
        guard let other = otherCandidates.first,
              let otherDesktop = spaces.desktopIndex(forWindow: other.windowID) else {
            info("  Ordinary onboarding switcher found no TextEdit target: \(service.listWindows())")
            return false
        }
        if spaces.currentDesktopIndex() != otherDesktop {
            guard spaces.switchToDesktop(index: otherDesktop),
                  waitFor({ spaces.currentDesktopIndex() == otherDesktop }) else { return false }
        }
        let fronted = service.frontWindow(windowID: other.windowID, ownerPID: other.ownerPID)
        let raised = service.raiseWindow(windowID: other.windowID)
        let activated = NSRunningApplication(processIdentifier: other.ownerPID)?
            .activate(options: [.activateAllWindows]) ?? false
        guard waitFor({
            service.frontmostApplicationPID() == other.ownerPID
                && liveKeyboardFocus()?.ownerPID == other.ownerPID
        }) else {
            info("  Ordinary onboarding switcher could not front TextEdit: fronted=\(fronted) "
                + "raised=\(raised) activated=\(activated) focus=\(String(describing: liveKeyboardFocus()))")
            return false
        }
        // Let the app-side workspace observer consume the activation before the shortcut. The live
        // keyboard owner changes first, and an immediate key can otherwise retain tutorial scope.
        wait(0.5)
        postFlagsChanged(flags: .maskCommand)
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        let visible = waitFor { overlayWindowIsOnScreen() }
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand)
        let ordinary = waitFor {
            readState()["tutorialOverlay"] == "false" && readState()["tutorialCoachAction"] == ""
                && (readState()["windowIDsBySpace"] ?? "").contains(String(other.windowID))
        }
        postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: .maskCommand)
        postFlagsChanged(flags: [])
        var tutorialRestored = false
        if let id = currentOnboardingTarget()?["lessonWindowID"].flatMap(UInt32.init), let app = onboardingApplication {
            if let tutorialDesktop = spaces.desktopIndex(forWindow: id),
               spaces.currentDesktopIndex() != tutorialDesktop {
                _ = spaces.switchToDesktop(index: tutorialDesktop)
                _ = waitFor { spaces.currentDesktopIndex() == tutorialDesktop }
            }
            tutorialRestored = waitFor(timeout: 8) {
                _ = service.frontWindow(windowID: id, ownerPID: app.processIdentifier)
                _ = service.raiseWindow(windowID: id)
                return service.frontmostApplicationPID() == app.processIdentifier
                    && liveKeyboardFocus()?.windowID == id
            }
        }
        info("  Ordinary onboarding switcher: window=\(other.windowID) desktop=\(otherDesktop) "
            + "visible=\(visible) ordinary=\(ordinary) tutorialRestored=\(tutorialRestored) "
            + "state=\(readState())")
        return visible && ordinary && tutorialRestored
    }
    test("The named Command-Tab target becomes the desktop lesson") { performOnboardingExercise(.workspace) }
    _ = takeScreenshot("11_onboarding_desktops")
    test("Command-Option-Tab reaches the next lesson on another real desktop") { performOnboardingExercise(.desktop) }
    _ = takeScreenshot("11_onboarding_move")
    test("Moving the named tutorial window to the requested desktop opens previews") { performOnboardingExercise(.moveWindow) }
    _ = takeScreenshot("11_onboarding_previews")
    test("Option-Tab reaches the named target without a capture gate") { performOnboardingExercise(.allWindows) }
    _ = takeScreenshot("11_tutorial_complete")
    // The last exercise ends with a Space switch, and the tutorial's AX tree can be empty for a
    // moment afterwards although its buttons are already drawn. Wait for the control to exist
    // rather than read that lag as a missing button.
    _ = waitFor(timeout: 5) { onboardingButton("Finish tutorial") != nil }
    test("Finishing the tutorial closes it without reopening setup") {
        onboardingPress("Finish tutorial") && !onboardingContains("Tutorial complete")
            && !onboardingContains("Welcome to Debut")
    }
    test("Tutorial can be replayed and exited without changing settings") {
        guard let before = loadOnboardingSettings(),
              onboardingMainMenuPress("Tutorial...", until: { onboardingContains("Hold Command and press Tab") }),
              onboardingPress("Skip lesson"), onboardingPress("Exit tutorial") else { return false }
        return waitFor { !onboardingContains("Debut tutorial") }
            && loadOnboardingSettings() == before
    }

    _ = terminateDebutAndWait()
    clearDiagnosticFile()
    let restoredApplication = launchDebut()
    let restoredApplicationReady = waitForDebutReady(restoredApplication)

    test("Debut relaunches normally after the onboarding check") {
        restoredApplicationReady
    }
    // The destination-based tutorial ends on another desktop. Subsequent dismissal fixtures
    // still live on Desktop 1, so explicitly return before their independent scenarios.
    postQuickSwitch(to: 0)
    _ = waitFor { SpaceService().currentDesktopIndex() == 0 }
    wait(0.5)

    _ = terminateDebutAndWait()
}

@MainActor
func scenario_settings_chrome() {
    // --- 14. Settings window chrome ---
    header("14. Settings window chrome")

    clearDiagnosticFile()
    let settingsApplication = launchDebut(arguments: ["--show-settings"])
    let settingsApplicationReady = waitForDebutReady(settingsApplication)
    let settingsWindowVisible = waitFor(timeout: 5) {
        settingsApplication.map { visibleWindowTitles(for: $0.processIdentifier).contains("Debut Settings") } ?? false
    }
    wait(0.25) // Let the first composited frame follow the window-server registration.

    let settingsWindowTitles = settingsApplication.map {
        visibleWindowTitles(for: $0.processIdentifier)
    } ?? []
    info("Visible Debut windows: \(settingsWindowTitles)")
    _ = takeScreenshot("13_settings_window")

    test("Settings integrates its controls into hidden transparent titlebar chrome") {
        settingsApplicationReady && settingsWindowVisible && readEvents().contains {
            $0["event"] == "settings_shown"
                && $0["fullSizeContentView"] == "true"
                && $0["titleHidden"] == "true"
                && $0["titlebarTransparent"] == "true"
                && $0["titlebarSeparatorHidden"] == "true"
        }
    }

    _ = terminateDebutAndWait()
    clearDiagnosticFile()
    let finalApplication = launchDebut()
    let finalApplicationReady = waitForDebutReady(finalApplication)

    test("Debut relaunches normally after the settings check") {
        finalApplicationReady
    }
}

@MainActor
func scenario_selected_window_dismissal() {
    // --- 15. Selected window dismissal ---
    header("15. Selected window dismissal")

    // Borrowing the settings scenario's relaunch coupled this group to that one; launch fresh.
    _ = terminateDebutAndWait()
    clearDiagnosticFile()
    let dismissalApplication = launchDebut()
    _ = waitForDebutReady(dismissalApplication)
    let dismissalPID = dismissalApplication?.processIdentifier
    postFlagsChanged(flags: [.maskCommand])
    postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
    _ = waitFor(timeout: 5) {
        readState()["overlayVisible"] == "true"
            && (Int(readState()["windowsInActiveSpace"] ?? "0") ?? 0) >= 2
    }
    _ = waitFor(timeout: 2) {
        readState()["selectedWindowIndex"] == "1"
    }
    wait(0.3)

    let dismissalStateBefore = readState()
    let windowsBeforeDismissal = Int(dismissalStateBefore["windowsInActiveSpace"] ?? "0") ?? 0
    let keyboardSelectionBeforeDismissalHover = dismissalStateBefore["selectedWindowIndex"]
    let dismissalActiveSpaceIndex = Int(dismissalStateBefore["activeSpaceIndex"] ?? "")
    let dismissalWindowOrder = SpaceController.decodeWindowIDs(
        dismissalStateBefore["windowIDsBySpace"] ?? ""
    )
    let hoveredWindowIDBeforeDismissal = dismissalActiveSpaceIndex.flatMap { index in
        dismissalWindowOrder.indices.contains(index) ? dismissalWindowOrder[index].first : nil
    }
    let selectedCardCenter = firstWindowCenter(in: dismissalStateBefore)
    let dismissalScreen = CGDisplayBounds(CGMainDisplayID())
    let dismissalMetrics = drawnMetrics(cardAspects: [activeSpaceCardAspects(in: dismissalStateBefore)])
    let dismissalHoverBefore = eventCursor()
    postMouseMove(to: CGPoint(x: dismissalScreen.maxX - 20, y: dismissalScreen.maxY - 20))
    wait(0.2)
    let dismissalHoverReady: Bool
    if let selectedCardCenter {
        postMouseMove(to: CGPoint(x: selectedCardCenter.x - 8, y: selectedCardCenter.y))
        wait(0.15)
        postMouseMove(to: CGPoint(x: selectedCardCenter.x + 8, y: selectedCardCenter.y))
        dismissalHoverReady = waitFor(timeout: 2) {
            let hovers = events(since: dismissalHoverBefore) {
                $0["event"] == "overlay_pointer_selection_changed"
            }
            return hovers.last?["windowIndex"] == "0"
                && readState()["selectedWindowIndex"] == "1"
        }
    } else {
        dismissalHoverReady = false
    }
    _ = takeScreenshot("14_selected_window_before_dismissal")
    let accessibleBeforeDismissal = dismissalPID.map(accessibilityStrings(for:)) ?? []

    // The whole row moves during a dismissal: the closed card shrinks and fades while the survivors
    // slide into the positions it vacated.
    let dismissalRegionCenter = selectedCardCenter.map { CGPoint(x: dismissalScreen.midX, y: $0.y) }
    let dismissalRegionSize = CGSize(
        width: dismissalScreen.width * 0.8,
        height: dismissalMetrics.cardHeight + 40
    )
    let dismissalRecorder = dismissalRegionCenter.map {
        MotionRecorder(centeredAt: $0, cropSizeInPoints: dismissalRegionSize)
    }
    let dismissalRecording = dismissalRecorder?.start() ?? false
    // The stream reports only frames the compositor actually redrew, so the still overlay yields the
    // one baseline frame this waits for rather than a run of duplicates.
    wait(0.25)

    postKeyDown(keyCode: CGKeyCode(kVK_ANSI_W), flags: [.maskCommand])
    postKeyUp(keyCode: CGKeyCode(kVK_ANSI_W), flags: [.maskCommand])

    _ = waitFor(timeout: 5) {
        (Int(readState()["windowsInActiveSpace"] ?? "0") ?? 0) == windowsBeforeDismissal - 1
    }
    wait(0.7)
    dismissalRecorder?.stop()
    _ = takeScreenshot("16_selected_window_dismissed")

    // The recording brackets the whole gesture, so its own ends are the two states the transition ran
    // between and no separate capture can disagree with them about format or framing.
    let dismissalMotionSamples = dismissalRecorder?.frames ?? []
    let beforeDismissalRegion = dismissalMotionSamples.first?.region
    let settledDismissalRegion = dismissalMotionSamples.last?.region
    // A frame matching neither the overlay before the key nor the one it settles into is a part-way
    // state, and a transition is a run of them. One alone proves nothing: with every stage animation
    // zeroed, a change landing between two of Debut's updates still produced a single such frame.
    let dismissalIntermediateRatios: [Double?] = dismissalMotionSamples.map { sample in
        guard let beforeDismissalRegion, let settledDismissalRegion,
              let changedSinceBefore = changedPixelRatio(from: beforeDismissalRegion, to: sample.region),
              let changedBeforeSettling = changedPixelRatio(from: sample.region, to: settledDismissalRegion)
        else { return nil }
        return min(changedSinceBefore, changedBeforeSettling)
    }
    let dismissalMotionFloor = 0.03
    let dismissalMotionRatio = dismissalIntermediateRatios.compactMap { $0 }.max()
    let dismissalIntermediateRegions = zip(dismissalMotionSamples, dismissalIntermediateRatios)
        .filter { _, ratio in (ratio ?? 0) >= dismissalMotionFloor }
        .map { sample, _ in sample.region }
    // Two part-way frames that also differ from each other rule out the one case a single frame
    // cannot: a discrete change caught between two of Debut's own updates, which holds one unchanging
    // state for as long as it lasts and so samples identically however many times it is caught.
    let dismissalIntermediateSpread = dismissalIntermediateRegions.indices
        .flatMap { first in
            dismissalIntermediateRegions[(first + 1)...].compactMap {
                changedPixelRatio(from: dismissalIntermediateRegions[first], to: $0)
            }
        }
        .max()
    if let index = dismissalIntermediateRatios.firstIndex(where: { $0 == dismissalMotionRatio }) {
        _ = writeRegion(dismissalMotionSamples[index].region, named: "15_selected_window_dismissal_motion")
    }
    // A stream reports far more frames than a log line can carry, and the still ones on either side of
    // the transition are the ones that say nothing.
    let dismissalSampleTrace = zip(dismissalMotionSamples, dismissalIntermediateRatios)
        .filter { _, ratio in (ratio ?? 0) > 0 }
        .prefix(24)
        .map { sample, ratio in
            String(format: "%.3fs:%@", sample.elapsed, ratio.map { String(format: "%.4f", $0) } ?? "none")
        }
        .joined(separator: ",")
    let dismissalSettledChangedPixelRatio = beforeDismissalRegion.flatMap { before in
        settledDismissalRegion.flatMap { changedPixelRatio(from: before, to: $0) }
    }
    let accessibleAfterDismissal = dismissalPID.map(accessibilityStrings(for:)) ?? []
    let dismissalEvents = readEvents()
    let closeEvent = dismissalEvents.last { $0["event"] == "close_selected_window" }
    let closedWindowID = closeEvent.flatMap { UInt32($0["windowID"] ?? "") }
    // Closing the window and forgetting it are separate steps, and only the second one shows up in the
    // card count this asserts on. Naming the events that followed the key separates "Debut never closed
    // it" from "Debut closed it and never learned it died".
    let eventsAfterClose = dismissalEvents.lastIndex { $0["event"] == "close_selected_window" }
        .map { dismissalEvents[($0 + 1)...].compactMap { $0["event"] } } ?? []
    // The card is found by the label Debut says it drew, never by the title this harness reads from
    // `kCGWindowName`. That title is gated behind Screen Recording, which the harness always holds and
    // Debut does not on a GitHub-hosted runner — so Debut draws the owner name there while the harness
    // looks up "two.txt", and the search misses however well dismissal worked. Duplicate labels are
    // expected in that case, since both TextEdit cards read "TextEdit"; the count still falls by one.
    let selectedCardLabel = closeEvent?["cardLabel"].flatMap { $0.isEmpty ? nil : $0 }
    let selectedTitleCountBefore = selectedCardLabel.map { label in
        accessibleBeforeDismissal.filter { $0 == label }.count
    } ?? 0
    let selectedTitleCountAfter = selectedCardLabel.map { label in
        accessibleAfterDismissal.filter { $0 == label }.count
    } ?? 0
    info(
        "Selected dismissal fixture: id=\(closedWindowID.map(String.init) ?? "none") "
            + "cardLabel=\(selectedCardLabel ?? "none") "
            + "accessibilityCount=\(selectedTitleCountBefore)->\(selectedTitleCountAfter) "
            + "accessibilityStrings=\(accessibleBeforeDismissal.count)->\(accessibleAfterDismissal.count) "
            + "windowsInActiveSpace=\(windowsBeforeDismissal)->\(readState()["windowsInActiveSpace"] ?? "none") "
            + "eventsAfterClose=[\(eventsAfterClose.joined(separator: ","))] "
            + "recording=\(dismissalRecording) "
            + "motionSamples=\(dismissalMotionSamples.count) "
            + "reduceMotion=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) "
            + "settledChangedPixelRatio=\(dismissalSettledChangedPixelRatio.map { String(format: "%.4f", $0) } ?? "none") "
            + "intermediatePixelRatio=\(dismissalMotionRatio.map { String(format: "%.4f", $0) } ?? "none") "
            + "intermediateFrames=\(dismissalIntermediateRegions.count) "
            + "intermediateSpread=\(dismissalIntermediateSpread.map { String(format: "%.4f", $0) } ?? "none") "
            + "sampleTrace=[\(dismissalSampleTrace)]"
    )

    test("Command-W visibly animates the selected card during dismissal") {
        guard let dismissalSettledChangedPixelRatio, let dismissalIntermediateSpread else { return false }
        return dismissalSettledChangedPixelRatio >= dismissalMotionFloor
            && dismissalIntermediateSpread >= dismissalMotionFloor
    }

    test("Command-W dismisses the targeted card while the overlay stays open") {
        guard windowsBeforeDismissal >= 2, selectedCardLabel != nil else { return false }
        return readState()["overlayVisible"] == "true"
            && selectedTitleCountBefore > 0
            && selectedTitleCountAfter < selectedTitleCountBefore
    }

    test("Command-W promotes the hovered card over the keyboard selection") {
        return keyboardSelectionBeforeDismissalHover == "1"
            && dismissalHoverReady
            && closedWindowID == hoveredWindowIDBeforeDismissal
    }

    postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    postKeyUp(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
    postFlagsChanged(flags: [])
    _ = terminateDebutAndWait()
}

@MainActor
func scenario_recycled_window_id() {
    // --- 16. A recycled window ID under a stale identity ---
    // A window ID surviving a relaunch is not proof it still names the same window — only its
    // owning process is. The previous defence compared a boot stamp and parked the whole session
    // on the slightest mismatch; `kern.boottime` drifts within a single boot from NTP slew, so it
    // fired on ordinary relaunches too, not only real reboots. The identity pass replacing it
    // parks exactly the one assignment whose bundle ID disagrees with the live window sitting at
    // its ID — this fixture forges precisely that, on a window ID that is genuinely live, not a
    // number nothing owns.
    header("16. A recycled window ID under a stale identity")

    let stateFile: URL = diagnosticFile
        .deletingLastPathComponent()
        .appendingPathComponent("state.json")
    let originalStateData = try? Data(contentsOf: stateFile)
    info("state.json diagnostics: path=\(stateFile.path) exists=\(FileManager.default.fileExists(atPath: stateFile.path)) "
        + "bytes=\(originalStateData?.count ?? -1)")
    if let originalStateData {
        let parsed = try? JSONSerialization.jsonObject(with: originalStateData) as? [String: Any]
        let stacks = parsed?["spaceStacks"] as? [[String: Any]]
        let windowCounts = (stacks ?? []).map { stack in
            (stack["spaces"] as? [[String: Any]] ?? []).map { ($0["windows"] as? [[String: Any]])?.count ?? -1 }
        }
        info("state.json parsed: stackCount=\(stacks?.count ?? -1) windowCountsPerStack=\(windowCounts)")
    }

    let ghostTitle = "Debut E2E Window From A Foreign Identity"
    let ghostBundleID = "com.debut.e2e.ghost-bundle"

    /// Rewrites the first live window's assignment to a foreign bundle ID and title while
    /// keeping its real window ID. That ID still names a real, live window once Debut relaunches
    /// — the app never quit — so the mismatch this plants is exactly what the identity pass
    /// exists to catch, not a window that is simply gone.
    ///
    /// Searches every space rather than assuming windows sit on space 0: the fixture windows
    /// consistently land on a non-first space (scenario 10 measures `windows=[0, 3, 0]`), so a
    /// hard-coded `spaces[0]` always found an empty list and silently skipped the whole scenario.
    func plantRecycledIdentity() -> (windowID: Int, realBundleID: String, realTitle: String)? {
        guard let originalStateData,
              var object = try? JSONSerialization.jsonObject(with: originalStateData) as? [String: Any],
              var stacks = object["spaceStacks"] as? [[String: Any]],
              !stacks.isEmpty
        else { return nil }

        for stackIndex in stacks.indices {
            guard var spaces = stacks[stackIndex]["spaces"] as? [[String: Any]] else { continue }
            for spaceIndex in spaces.indices {
                guard var windows = spaces[spaceIndex]["windows"] as? [[String: Any]],
                      !windows.isEmpty,
                      let windowID = windows[0]["windowID"] as? Int,
                      let realBundleID = windows[0]["ownerBundleID"] as? String,
                      let realTitle = windows[0]["windowTitle"] as? String
                else { continue }

                windows[0]["ownerBundleID"] = ghostBundleID
                windows[0]["ownerName"] = "Ghost"
                windows[0]["windowTitle"] = ghostTitle
                spaces[spaceIndex]["windows"] = windows
                stacks[stackIndex]["spaces"] = spaces
                object["spaceStacks"] = stacks

                guard let data = try? JSONSerialization.data(withJSONObject: object),
                      (try? data.write(to: stateFile, options: .atomic)) != nil
                else { return nil }
                return (windowID, realBundleID, realTitle)
            }
        }
        return nil
    }

    if let planted = plantRecycledIdentity() {
        clearDiagnosticFile()
        let application = launchDebut()
        let ready = waitForDebutReady(application)

        let recycledEvent = readEvents().first {
            $0["event"] == "window_made_dormant"
                && $0["reason"] == "id_recycled"
                && Int($0["windowID"] ?? "") == planted.windowID
        }

        // The failure the user sees is a card in the overlay, so gather that evidence while
        // Debut is still up, before quitting flushes the model to disk.
        postFlagsChanged(flags: [.maskCommand])
        postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        let overlayShown = waitFor(timeout: 5) { readState()["overlayVisible"] == "true" }
        wait(0.5)
        let _ = takeScreenshot("16_recycled_identity_overlay")
        let overlayStrings = application.map { accessibilityStrings(for: $0.processIdentifier) } ?? []
        postKeyUp(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
        // Command is still held; an Escape without it would read as a missed release and commit.
        postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
        postKeyUp(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
        postFlagsChanged(flags: [])

        _ = terminateDebutAndWait()
        let finalData = try? Data(contentsOf: stateFile)
        let finalObject = finalData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let finalSpaceWindows = (finalObject?["spaceStacks"] as? [[String: Any]] ?? []).flatMap { stack in
            (stack["spaces"] as? [[String: Any]] ?? []).flatMap { $0["windows"] as? [[String: Any]] ?? [] }
        }
        let finalDormant = (finalObject?["dormantWindowAssignments"] as? [[String: Any]] ?? [])
            .compactMap { $0["window"] as? [String: Any] }

        info("Recycled identity: windowID=\(planted.windowID) realBundle=\(planted.realBundleID) "
            + "ready=\(ready) recycledEvent=\(recycledEvent ?? [:])")

        test("The stale assignment is parked as a recycled ID, not silently kept live") {
            guard ready else { info("  Debut did not become ready"); return false }
            guard recycledEvent != nil else {
                info("  no window_made_dormant/id_recycled event for windowID \(planted.windowID)")
                return false
            }
            return true
        }

        test("The real window behind the recycled ID is recovered under its own identity") {
            guard ready else { return false }
            guard let liveEntry = finalSpaceWindows.first(where: { $0["windowID"] as? Int == planted.windowID }) else {
                info("  window \(planted.windowID) is not live in any space after relaunch")
                return false
            }
            let bundleID = liveEntry["ownerBundleID"] as? String
            if bundleID != planted.realBundleID { info("  window \(planted.windowID) carries bundleID \(bundleID ?? "nil")") }
            return bundleID == planted.realBundleID
        }

        test("The foreign identity is retained as a dormant assignment, not deleted") {
            let retained = finalDormant.contains { $0["windowTitle"] as? String == ghostTitle }
            if !retained { info("  no dormant assignment carries the ghost title") }
            return retained
        }

        test("The overlay shows no window under the foreign identity") {
            guard ready, overlayShown else {
                info("  overlay did not open (ready=\(ready), shown=\(overlayShown))")
                return false
            }
            guard !overlayStrings.isEmpty else {
                info("  read no accessibility strings from the overlay")
                return false
            }
            let leaked = overlayStrings.filter { $0.contains(ghostTitle) }
            if !leaked.isEmpty { info("  overlay still labels: \(leaked)") }
            return leaked.isEmpty
        }

        if let originalStateData {
            try? originalStateData.write(to: stateFile, options: .atomic)
        }
    } else {
        let reason = "no saved state to doctor"
        skipTest("The stale assignment is parked as a recycled ID, not silently kept live", reason: reason)
        skipTest("The real window behind the recycled ID is recovered under its own identity", reason: reason)
        skipTest("The foreign identity is retained as a dormant assignment, not deleted", reason: reason)
        skipTest("The overlay shows no window under the foreign identity", reason: reason)
    }
}

@MainActor
func scenario_startup_discovery() {
    // --- 16b. Startup discovers windows on every desktop, not just the active one ---
    // Root cause 1: `kAXWindows` only returns the active Space's windows, so before Stage 1/2 a
    // first pass only ever picked up windows on the desktop the user happened to be standing on,
    // and the rest trickled in over the following seconds as focus moved between them. Unit tests
    // fake the enumeration; this is the only place a real relaunch against real desktops can catch
    // the AX-only path coming back. Gated on its own precondition rather than sharing scenario 16's
    // gate: this needs two desktops *and* a window parked on the non-active one, which scenario 16
    // does not set up.
    header("16b. Startup discovers windows on every desktop")

    let coverageSpaceService = SpaceService()
    let coverageDesktopCount = coverageSpaceService.userDesktops().count
    let coverageGateReason: String? = coverageDesktopCount < 2
        ? "This host has one desktop, so there is nowhere else a window could hide"
        : (!coverageSpaceService.canMoveWindows
            ? "The bridged window-server move is inert on this host, so a window cannot be placed on a second desktop"
            : nil)

    if let coverageGateReason {
        skipTest("windows_reconciled liveCount covers windows on every desktop at startup",
                 reason: coverageGateReason)
    } else {
        // Scenario 16 always ends with Debut terminated, whether or not its fixture planted —
        // there is nothing running here to read state from until this scenario launches its own.
        // The diagnostic file must be cleared first: otherwise waitForDebutReady finds scenario
        // 16's leftover app_ready event and reports ready before this instance's event tap is
        // actually live, so the Cmd+Tab below races the real launch and gets silently dropped.
        clearDiagnosticFile()
        let coverageSetupApplication = launchDebut()
        let coverageSetupReady = waitForDebutReady(coverageSetupApplication)

        if !coverageSetupReady {
            skipTest("windows_reconciled liveCount covers windows on every desktop at startup",
                     reason: "Debut did not become ready to set up the coverage fixture")
        } else {
            // Move one window onto the next desktop over, the same bridged keyboard move 10b
            // proves is real, so the relaunch below has a window sitting off the active desktop.
            // Mirrors 10b exactly: the origin space is read from inside the open overlay, not
            // before it opens — opening the overlay resets `selectedSpaceIndex` to the active
            // space, and computing origin from a stale pre-overlay snapshot desynced the two.
            let coverageMovesBefore = eventCursor()

            postFlagsChanged(flags: [.maskCommand])
            wait(0.1)
            postKeyDown(keyCode: CGKeyCode(kVK_Tab), flags: [.maskCommand])
            // A fresh launch's event tap/session takes longer to become responsive than a flat
            // 0.8s covers — scenario 16 polls for the same fresh-launch overlay-open and this one
            // must too, or the digit press below lands before there is any overlay to receive it.
            _ = waitFor(timeout: 5) { readState()["overlayVisible"] == "true" }
            wait(0.5)

            let openStateDump = readState()
            let coverageOpenCounts = spaceWindowCounts(in: openStateDump)
            let coverageOrigin = coverageOpenCounts.indices.first {
                $0 < coverageOpenCounts.count - 1 && coverageOpenCounts[$0] > 0
            } ?? -1
            info("Coverage overlay opened: overlayVisible=\(openStateDump["overlayVisible"] ?? "nil") "
                + "selectedSpaceIndex=\(openStateDump["selectedSpaceIndex"] ?? "nil") "
                + "spaceCount=\(openStateDump["spaceCount"] ?? "nil") origin=\(coverageOrigin)")

            if coverageOrigin < 0 {
                postKeyDown(keyCode: CGKeyCode(kVK_Escape), flags: [.maskCommand])
                postFlagsChanged(flags: [])
                skipTest("windows_reconciled liveCount covers windows on every desktop at startup",
                         reason: "No space has both a window and a next space to move it to")
            } else {
                postKeyDown(keyCode: digitKeyCode(coverageOrigin + 1), flags: [.maskCommand])
                let coverageOriginSelected = waitFor {
                    Int(readState()["selectedSpaceIndex"] ?? "") == coverageOrigin
                }
                let afterDigitState = readState()
                info("Coverage after digit: overlayVisible=\(afterDigitState["overlayVisible"] ?? "nil") "
                    + "selectedSpaceIndex=\(afterDigitState["selectedSpaceIndex"] ?? "nil") "
                    + "originSelected=\(coverageOriginSelected)")
                let coverageBeforeCounts = spaceWindowCounts(in: readState())

                postKeyDown(keyCode: CGKeyCode(kVK_DownArrow), flags: [.maskCommand])
                wait(1.0)
                postFlagsChanged(flags: [])
                for _ in 0..<30 {
                    if !events(since: coverageMovesBefore, where: { $0["event"] == "window_moved_by_key" }).isEmpty,
                       readState()["overlayVisible"] == "false" {
                        break
                    }
                    wait(0.1)
                }

                let coverageMovedCounts = spaceWindowCounts(in: readState())
                let coverageExpectedIDs = SpaceController.decodeWindowIDs(
                    readState()["windowIDsBySpace"] ?? ""
                )
                let coverageTotalBeforeRelaunch = coverageMovedCounts.reduce(0, +)
                let coverageMoveLanded = coverageMovedCounts.indices.contains(coverageOrigin + 1)
                    && coverageMovedCounts[coverageOrigin + 1] == coverageBeforeCounts[coverageOrigin + 1] + 1

                info("Coverage setup: origin=\(coverageOrigin) originSelected=\(coverageOriginSelected) "
                    + "open=\(coverageOpenCounts) before=\(coverageBeforeCounts) moved=\(coverageMovedCounts) "
                    + "moveLanded=\(coverageMoveLanded)")

                _ = terminateDebutAndWait()
                clearDiagnosticFile()
                let coverageApplication = launchDebut()
                let coverageReady = waitForDebutReady(coverageApplication)
                let coverageFirstReconcile = readEvents().first { $0["event"] == "windows_reconciled" }
                let coverageLiveCount = Int(coverageFirstReconcile?["liveCount"] ?? "") ?? -1

                info("Coverage: moveLanded=\(coverageMoveLanded) before=\(coverageTotalBeforeRelaunch) "
                    + "ready=\(coverageReady) firstReconcile=\(coverageFirstReconcile ?? [:])")

                test("windows_reconciled liveCount covers windows on every desktop at startup") {
                    guard coverageMoveLanded else {
                        info("  the setup move did not land, nothing to measure")
                        return false
                    }
                    guard coverageReady else { info("  Debut did not become ready"); return false }
                    guard coverageFirstReconcile != nil else {
                        info("  no windows_reconciled event at startup")
                        return false
                    }
                    guard firstReconciliationContains(
                        expected: coverageExpectedIDs, event: coverageFirstReconcile ?? [:]
                    ) else {
                        info("  first reconciliation missed a previously tracked window or its desktop: "
                            + "expected=\(coverageExpectedIDs), actual=\(coverageFirstReconcile?["windowIDsBySpace"] ?? "none")")
                        return false
                    }
                    guard coverageLiveCount >= coverageTotalBeforeRelaunch else { return false }
                    return true
                }
            }
        }
    }
}

func windowTitle(of element: AXUIElement) -> String? {
    var titleRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success
    else { return nil }
    return titleRef as? String
}

/// The identity Debut keys a window on, and one no permission gates. A title cannot serve here:
/// `kCGWindowName` is withheld from an app without Screen Recording, so on a hosted runner Debut
/// labels every card with its owner's name while this harness — which does hold the permission —
/// reads the real title, and the two can never meet.
func windowIdentifier(of element: AXUIElement) -> CGWindowID? {
    var windowID = CGWindowID(0)
    guard _AXUIElementGetWindow(element, &windowID) == .success, windowID != 0 else { return nil }
    return windowID
}

@MainActor
func scenario_launch_focus_and_resize() {
    // --- 17. Focus inside an app that just launched ---
    // Registering kAXFocusedWindowChanged is refused while the target app is still starting up —
    // measured at -25204 for nine of nine freshly launched apps, with the AX server silent for the
    // first 0.8-2.9s while Debut sees the activation ~0.2s in. Debut recorded the pid regardless,
    // so the observer stayed dead for that app's whole first activation and focus moving between
    // its own windows never reached the MRU order. Unit tests can only fake that refusal; a real
    // launching app is the only thing that produces it.
    header("17. Focus inside an app that just launched")

    let launchFocusCheck = "Focus moving inside a just-launched app reaches the MRU order"


    func focusedWindowTitle(for processIdentifier: pid_t) -> String? {
        focusedWindowElement(for: processIdentifier).flatMap(windowTitle(of:))
    }


    func focusedWindowIdentifier(for processIdentifier: pid_t) -> CGWindowID? {
        focusedWindowElement(for: processIdentifier).flatMap(windowIdentifier(of:))
    }

    /// Where Debut ranks a window: which space holds it, and its position there with the most
    /// recently used first. Positions from two different spaces do not compare.
    func mruSlot(of windowID: CGWindowID, in order: [[CGWindowID]]) -> (space: Int, position: Int)? {
        for (space, windows) in order.enumerated() {
            if let position = windows.firstIndex(of: windowID) { return (space, position) }
        }
        return nil
    }

    func reportedMRUOrder() -> [[CGWindowID]] {
        SpaceController.decodeWindowIDs(readState()["windowIDsBySpace"] ?? "")
    }

    if NSRunningApplication.runningApplications(withBundleIdentifier: debutBundleID).isEmpty {
        clearDiagnosticFile()
        _ = waitForDebutReady(launchDebut())
    }
    // Two files so the app comes up with two windows whose titles cannot be confused with the
    // shared fixture's, and so focus has somewhere to move without leaving the app.
    let launchFocusFixtures = ["mru-alpha.txt", "mru-beta.txt"].map {
        writeFixtureFile(named: $0, contents: "Debut E2E \($0)\n")
    }

    // A new instance, not the shared fixture's: the refusal is per process, so only a pid whose AX
    // server has never answered reproduces it.
    var launchFocusPID: pid_t = -1
    if let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        let ready = DispatchSemaphore(value: 0)
        NSWorkspace.shared.open(
            launchFocusFixtures,
            withApplicationAt: editor,
            configuration: configuration
        ) { app, _ in
            launchFocusPID = app?.processIdentifier ?? -1
            ready.signal()
        }
        _ = ready.wait(timeout: .now() + 20)
    }

    let launchFocusOpened = launchFocusPID > 0 && waitFor(timeout: 15) {
        visibleWindowTitles(for: launchFocusPID).count >= 2
    }
    // Wait for Debut to track the two actual windows. Their mere AX existence does not mean its
    // launch-discovery and observer-retry work has finished.
    @MainActor
    func trackedLaunchFocusCandidates() -> [AXUIElement] {
        var windowsRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(launchFocusPID),
            kAXWindowsAttribute as CFString,
            &windowsRef
        )
        let trackedIDs = Set(reportedMRUOrder().flatMap { $0 })
        return (windowsRef as? [AXUIElement] ?? []).filter {
            windowIdentifier(of: $0).map(trackedIDs.contains) ?? false
        }
    }
    let launchFocusTracked = launchFocusOpened && waitFor(timeout: 12) {
        trackedLaunchFocusCandidates().count >= 2
    }

    // Focus is moved through AX rather than Command-`, which the VM does not deliver to the app:
    // this has to be an in-app window change, so no synthetic click or app switch will do, and
    // setting kAXMain is the request macOS itself answers with kAXFocusedWindowChanged.
    func focusWindow(_ window: AXUIElement) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    // Both ends of the move are windows Debut already tracks. TextEdit restores documents from the
    // instance the shared fixture is running, so the app can come up with a window this scenario
    // never asked for, and starting from that one would read as a focus change that never landed.
    let launchFocusCandidates = launchFocusTracked ? trackedLaunchFocusCandidates() : []
    if let origin = launchFocusCandidates.first {
        focusWindow(origin)
        _ = waitFor(timeout: 5) {
            focusedWindowIdentifier(for: launchFocusPID) == windowIdentifier(of: origin)
        }
    }
    let launchFocusBeforeID = focusedWindowIdentifier(for: launchFocusPID)
    let launchFocusTarget = launchFocusCandidates.first {
        windowIdentifier(of: $0) != launchFocusBeforeID
    }
    if let launchFocusTarget { focusWindow(launchFocusTarget) }
    let launchFocusMoved = waitFor(timeout: 5) {
        let now = focusedWindowIdentifier(for: launchFocusPID)
        return now != nil && now != launchFocusBeforeID
    }
    let launchFocusAfterID = focusedWindowIdentifier(for: launchFocusPID)

    // The state block refreshes on every reported event and the activation reports one, so the
    // order is polled for rather than read once.
    _ = waitFor(timeout: 5) {
        guard let launchFocusAfterID, let launchFocusBeforeID else { return false }
        let order = reportedMRUOrder()
        guard let after = mruSlot(of: launchFocusAfterID, in: order),
              let before = mruSlot(of: launchFocusBeforeID, in: order)
        else { return false }
        return after.space == before.space && after.position < before.position
    }
    let launchFocusOrder = reportedMRUOrder()
    let launchFocusBeforeSlot = launchFocusBeforeID.flatMap { mruSlot(of: $0, in: launchFocusOrder) }
    let launchFocusAfterSlot = launchFocusAfterID.flatMap { mruSlot(of: $0, in: launchFocusOrder) }
    let launchFocusEvents = readEvents().filter {
        ($0["event"] ?? "").hasPrefix("focus_observer_")
    }

    // Titles are the harness's own reading and are logged for a human only: Debut cannot see them
    // wherever Screen Recording is denied, so nothing here asserts on them.
    info("Launch focus: pid=\(launchFocusPID) opened=\(launchFocusOpened) "
        + "windows=\(visibleWindowTitles(for: launchFocusPID)) "
        + "focusedTitle=\(focusedWindowTitle(for: launchFocusPID) ?? "nil") "
        + "before=\(launchFocusBeforeID.map(String.init) ?? "nil") "
        + "after=\(launchFocusAfterID.map(String.init) ?? "nil") moved=\(launchFocusMoved) "
        + "tracked=\(launchFocusCandidates.compactMap(windowIdentifier(of:))) "
        + "reportedOrder=\(launchFocusOrder) "
        + "beforeSlot=\(launchFocusBeforeSlot.map { "\($0.space):\($0.position)" } ?? "none") "
        + "afterSlot=\(launchFocusAfterSlot.map { "\($0.space):\($0.position)" } ?? "none")")
    for event in launchFocusEvents { info("  \(event)") }

    if !launchFocusOpened {
        skipTest(launchFocusCheck, reason: "A second TextEdit instance did not open two windows")
    } else if launchFocusCandidates.count < 2 {
        // Discovering the windows of an app that just launched is Debut's own job, so this is a
        // failure rather than a fixture that could not run — and saying so keeps it from reading
        // as the AX skip below, which is about macOS not moving focus.
        test(launchFocusCheck) {
            info("  Debut tracks \(launchFocusCandidates.count) of the launched app's windows, so "
                + "focus had nowhere tracked to move")
            return false
        }
    } else if !launchFocusMoved {
        // Debut is not being measured here: macOS never moved focus, so there is nothing it could
        // have observed. Failing would report a Debut regression for a fixture that did not run.
        skipTest(launchFocusCheck, reason: "AX did not move focus within the launched app")
    } else {
        test(launchFocusCheck) {
            guard let after = launchFocusAfterSlot else {
                info("  the newly focused window \(launchFocusAfterID.map(String.init) ?? "nil") "
                    + "is in no space Debut reports")
                return false
            }
            guard let before = launchFocusBeforeSlot else {
                info("  the previously focused window \(launchFocusBeforeID.map(String.init) ?? "nil") "
                    + "is in no space Debut reports")
                return false
            }
            guard after.space == before.space else {
                info("  the two windows sit on spaces \(after.space) and \(before.space), so their "
                    + "positions do not compare")
                return false
            }
            guard after.position < before.position else {
                info("  window \(launchFocusAfterID.map(String.init) ?? "nil") is still behind "
                    + "\(launchFocusBeforeID.map(String.init) ?? "nil"), so the focus change never "
                    + "reached the model")
                return false
            }
            return true
        }
    }

    // Registration is answered by the app's AX server alone, so this stands whatever became of the
    // focus move above.
    if launchFocusOpened {
        if !launchFocusMoved && launchFocusCandidates.count >= 2 {
            skipTest("The focused-window observer is never left refused by a launching app",
                     reason: "AX did not move focus inside the fixture app")
        } else {
            test("The focused-window observer is never left refused by a launching app") {
                let failures = launchFocusEvents.filter {
                    $0["event"] == "focus_observer_registration_failed"
                        && $0["pid"] == "\(launchFocusPID)"
                }
                if !failures.isEmpty {
                    info("  registration gave up on pid \(launchFocusPID): \(failures)")
                }
                // A successful MRU change after the native in-app focus action is positive evidence
                // that the observer works, including its immediate-success path, which emits no event.
                return launchFocusTracked && launchFocusMoved
                    && launchFocusBeforeSlot != nil && launchFocusAfterSlot != nil
                    && launchFocusAfterSlot?.space == launchFocusBeforeSlot?.space
                    && (launchFocusAfterSlot?.position ?? .max) < (launchFocusBeforeSlot?.position ?? .max)
                    && failures.isEmpty
            }
        }
    }

    // Keep the just-launched TextEdit alive for the resize scenario below.

    // --- 18. A resized window reshapes its card ---
    // Sizes reach the model from discovery alone, and resizing a window runs none of it. The card
    // then keeps the shape the window had at the last app switch, which is what this catches: no
    // app is activated between the resize and the reading, so only a resize notification can
    // account for the new shape.
    header("18. A resized window reshapes its card")

    // Use the exact process and windows established above. The first TextEdit process
    // may own a window on another desktop, where kAXFocusedWindow cannot reach it.
    let resizeFixtureWindow = launchFocusCandidates.first
    if let resizeFixtureWindow {
        focusWindow(resizeFixtureWindow)
        wait(1)
    }

    if let resizeFixtureWindow, let originalSize = windowSize(resizeFixtureWindow) {
        // Activating the fixture above is the last app switch in this scenario, so the aspects read
        // here are the ones discovery can account for. Anything new after the resize is not.
        let resizedWindowID = windowIdentifier(of: resizeFixtureWindow)
        let aspectBefore = resizedWindowID.flatMap { reportedAspect(for: $0, in: readState()) }
        let settledSize = resizeWindow(
            resizeFixtureWindow,
            to: CGSize(width: 560, height: 520),
            from: originalSize
        ) ?? originalSize
        let originalAspect = originalSize.width / originalSize.height
        let wanted = settledSize.width / settledSize.height
        // The state block refreshes on any reported event, so poll rather than read once.
        let matched = waitFor(timeout: 5) {
            guard let resizedWindowID, let aspectBefore,
                  let after = reportedAspect(for: resizedWindowID, in: readState()) else { return false }
            return abs(after - wanted) < 0.05 && abs(after - aspectBefore) > 0.1
        }
        info("Resize fixture: from=\(Int(originalSize.width))x\(Int(originalSize.height)) "
            + "to=\(Int(settledSize.width))x\(Int(settledSize.height)) "
            + "windowID=\(resizedWindowID.map(String.init) ?? "none") "
            + "wantedAspect=\(String(format: "%.3f", wanted)) before=\(aspectBefore.map(String.init) ?? "none") "
            + "after=\(resizedWindowID.flatMap { reportedAspect(for: $0, in: readState()) }.map(String.init) ?? "none")")

        if abs(wanted - originalAspect) > 0.1 {
            test("A resized window reports its new shape without an app switch") { matched }
        } else {
            skipTest(
                "A resized window reports its new shape without an app switch",
                reason: "The fixture window kept its shape, so there is nothing to observe"
            )
        }

        _ = resizeWindow(resizeFixtureWindow, to: originalSize, from: settledSize)
    } else {
        skipTest(
            "A resized window reports its new shape without an app switch",
            reason: "The launch-focus fixture has no accessible window to resize"
        )
    }

    NSRunningApplication(processIdentifier: launchFocusPID)?.forceTerminate()
}

@MainActor
func scenario_move_duration_sweep() {
    // --- Consecutive window moves at every duration offered by the Settings slider. ---
    let moveDurations = moveDurationValues(full: fullMoveDurationProfile)
    header("Focused-window move shortcuts: \(moveDurations.count) switch durations (\(fullMoveDurationProfile ? "full" : "ordinary") profile)")
    let moveSettingsBackup = try? Data(contentsOf: settingsFile)
    let moveWindows = AccessibilityWindowService()
    let moveSpaces = SpaceService()
    // Arriving on a desktop restores its front process, and that activation lands asynchronously, so
    // focus taken before it settles is handed straight back. Activate and front the window until both
    // the foreground process and the keyboard focus agree on the fixture.
    func focusMoveFixture(_ window: WindowInfo, timeout: TimeInterval = 8) -> Bool {
        waitFor(timeout: timeout) {
            _ = NSRunningApplication(processIdentifier: window.ownerPID)?
                .activate(options: [.activateAllWindows])
            guard moveWindows.frontWindow(windowID: window.windowID, ownerPID: window.ownerPID) else { return false }
            _ = moveWindows.raiseWindow(windowID: window.windowID)
            wait(0.3)
            let focus = liveKeyboardFocus()
            return moveWindows.frontmostApplicationPID() == window.ownerPID
                && focus?.ownerPID == window.ownerPID && focus?.windowID == window.windowID
        }
    }
    // This scenario used to adopt whichever TextEdit window an earlier one happened to leave behind,
    // but by the time it runs there is none on this desktop: 16b moves the last one away to prove
    // startup reconcile reaches other desktops, and 18 terminates the instance it launched. Launch a
    // dedicated instance on desktop 0 instead — `listWindows()` only reports the desktop being shown,
    // so a window it returns after this switch is already the one the sweep needs.
    _ = moveSpaces.switchToDesktop(index: 0)
    _ = waitFor { moveSpaces.currentDesktopIndex() == 0 }
    let moveFixtureURL = writeFixtureFile(
        named: "window-move-chaining.txt",
        contents: "Debut window move chaining fixture\n"
    )
    let moveFixturePID = launchNewTextEditInstance(opening: [moveFixtureURL])
    _ = waitFor(timeout: 15) {
        moveWindows.listWindows().contains {
            $0.ownerPID == moveFixturePID && moveSpaces.desktopIndex(forWindow: $0.windowID) == 0
        }
    }
    let moveFixtureWindow = moveWindows.listWindows().first {
        $0.ownerPID == moveFixturePID && moveSpaces.desktopIndex(forWindow: $0.windowID) == 0
    }
    let moveFixture = moveFixtureWindow.flatMap { focusMoveFixture($0) ? $0 : nil }

    if moveSpaces.desktopCount() >= 4, let fixture = moveFixture {
        var measurements: [[String: Any]] = []
        for milliseconds in moveDurations {
            _ = terminateDebutAndWait()
            var settings = (try? settingsStore.loadSettings()) ?? AppSettings()
            settings.features.workspaceIsolation = true
            settings.features.numberShortcuts = true
            settings.excludedBundleIDs.removeAll { $0 == fixture.ownerBundleID }
            settings.spaceSwitchDuration = Double(milliseconds) / 1_000
            try? settingsStore.saveSettings(settings)
            clearDiagnosticFile()
            let ready = waitForDebutReady(launchDebut())
            // Each relaunched Debut can block its main thread for seconds the first time it shows
            // the desktop switch indicator, while DockGlass tunes the glass (3.9 s and 4.3 s on the
            // 2026-12-15 hosted nightly). Show it once here so the chain timing below excludes it.
            let indicatorCursor = eventCursor()
            _ = quickSwitch(to: 1, using: moveSpaces)
            postQuickSwitch(to: 0)
            let atFirst = waitFor(timeout: 15) {
                moveSpaces.currentDesktopIndex() == 0
                    && readState()["activeSpaceIndex"] == "0"
                    && !events(since: indicatorCursor) {
                        $0["event"] == "desktop_switch_indicator_shown" && $0["desktopPosition"] == "1"
                    }.isEmpty
            }
            if !atFirst {
                info("  Indicator warm-up did not return to desktop 1: desktop="
                    + "\(moveSpaces.currentDesktopIndex().map(String.init) ?? "none") "
                    + "model=\(readState()["activeSpaceIndex"] ?? "none") "
                    + "indicators=\(events(since: indicatorCursor) { $0["event"] == "desktop_switch_indicator_shown" })")
            }
            let focused = focusMoveFixture(fixture)

            func postMoveArrow(_ code: Int) {
                postKeyDown(keyCode: CGKeyCode(code), flags: [.maskCommand, .maskAlternate])
                postKeyUp(keyCode: CGKeyCode(code), flags: [.maskCommand, .maskAlternate])
            }
            func atEndpoint(_ index: Int) -> Bool {
                let focus = liveKeyboardFocus()
                return moveSpaces.currentDesktopIndex() == index
                    && moveSpaces.desktopIndex(forWindow: fixture.windowID) == index
                    && focus?.ownerPID == fixture.ownerPID && focus?.windowID == fixture.windowID
                    && Int(readState()["activeSpaceIndex"] ?? "") == index
            }
            func endpointDescription() -> String {
                let focus = liveKeyboardFocus()
                return "desktop=\(moveSpaces.currentDesktopIndex().map(String.init) ?? "none") "
                    + "windowDesktop=\(moveSpaces.desktopIndex(forWindow: fixture.windowID).map(String.init) ?? "none") "
                    + "keyboard=\(focus?.ownerPID.description ?? "none")/\(focus?.windowID.description ?? "none") "
                    + "expected=\(fixture.ownerPID)/\(fixture.windowID) model=\(readState()["activeSpaceIndex"] ?? "none") "
                    + "workspacePID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier.description ?? "none")"
            }
            // KHA-788: the chain intermittently stops a hop short with focus on another process.
            // Name that process and its window, and what Debut did, instead of a bare PID.
            func focusThiefDescription(since cursor: UInt64) -> String {
                let focus = liveKeyboardFocus()
                let owner = focus.flatMap { NSRunningApplication(processIdentifier: $0.ownerPID) }
                let ownerWindow = focus.flatMap { focused in
                    moveWindows.listWindows().first { $0.windowID == focused.windowID }
                }
                let debutEvents = events(since: cursor) { event in
                    let name = event["event"] ?? ""
                    return name.contains("move") || name.contains("switch") || name.contains("refus")
                        || name.contains("activation") || name.contains("yield")
                        || (event["keyEvent"] ?? "").contains("Adjacent")
                }.map { event in
                    ([event["event"] ?? "?"] + event.keys.sorted()
                        .filter { !["event", "timestamp", "uptimeNanoseconds"].contains($0) }
                        .map { "\($0)=\(event[$0] ?? "")" }).joined(separator: " ")
                }
                return "focus owner: pid=\(focus?.ownerPID.description ?? "none") "
                    + "bundle=\(owner?.bundleIdentifier ?? "none") name=\(owner?.localizedName ?? "none") "
                    + "window=\(focus?.windowID.description ?? "none") title=\(ownerWindow?.title ?? "unknown") "
                    + "isFixture=\(focus?.ownerPID == fixture.ownerPID)\n"
                    + debutEvents.map { "      \($0)" }.joined(separator: "\n")
            }
            func focusConfirmation(afterMoveTo index: Int, since cursor: UInt64) -> UInt64? {
                let evidence = events(since: cursor) {
                    $0["windowID"] == "\(fixture.windowID)"
                        && ($0["event"] == "window_focus_delivery_confirmed"
                            || ($0["event"] == "focused_window_moved" && $0["toSpaceIndex"] == "\(index)"))
                }
                guard let arrival = evidence.lastIndex(where: { $0["event"] == "focused_window_moved" })
                else { return nil }
                let confirmation = evidence[arrival...].last { $0["event"] == "window_focus_delivery_confirmed" }
                return confirmation?["uptimeNanoseconds"].flatMap { UInt64($0) }
            }
            // Time each leg to Debut's own confirmation, not to atEndpoint: its Accessibility reads
            // of TextEdit saw the endpoint 1.3 s after Debut confirmed it on a hosted runner.
            func chainLeg(_ codes: [Int], to index: Int)
                -> (landed: Bool, elapsed: TimeInterval, observed: TimeInterval) {
                let cursor = eventCursor()
                let start = DispatchTime.now().uptimeNanoseconds
                // No settling between presses: later commands must retain the original window even
                // when Dock is still on its first hop. Mix both aliases in the same traversal.
                for code in codes {
                    postMoveArrow(code)
                    wait(0.04)
                }
                var confirmed: UInt64?
                let landed = waitFor(timeout: 5) {
                    confirmed = focusConfirmation(afterMoveTo: index, since: cursor)
                    return atEndpoint(index) && confirmed != nil
                }
                let observed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                return (landed, confirmed.map { (Double($0) - Double(start)) / 1e9 } ?? observed, observed)
            }
            let chainEventsBefore = eventCursor()
            let forward = chainLeg([kVK_RightArrow, kVK_DownArrow, kVK_RightArrow], to: 3)
            let (forwardLanded, forwardElapsed) = (forward.landed, forward.elapsed)
            let forwardDescription = endpointDescription()
            wait(0.15)
            let stillFocused = atEndpoint(3)
            let reverse = chainLeg([kVK_LeftArrow, kVK_UpArrow, kVK_LeftArrow], to: 0)
            let (reverseLanded, reverseElapsed) = (reverse.landed, reverse.elapsed)
            // Leave margin for guest scheduling, but catch per-key delays or stalled confirmations.
            // Every hop after the first waits for the Dock to settle on purpose (KHA-1095); left
            // out, those waits ate 0.2s of the margin and a guest stall failed a chain that
            // landed correctly (KHA-1109).
            let settleWaits = 2 * SpaceController.defaultWindowMoveSettleDelay
            let responsivenessBudget = 3 * settings.spaceSwitchDuration + settleWaits + 1.0
            if !forwardLanded || !reverseLanded
                || forwardElapsed >= responsivenessBudget || reverseElapsed >= responsivenessBudget {
                info("  Forward: \(forwardDescription); reverse: \(endpointDescription()); "
                    + "budget=\(Int(responsivenessBudget * 1_000)) ms")
                info("  \(focusThiefDescription(since: chainEventsBefore))")
            }
            test("Command-Option arrows chain 1→4→1 with focus at \(milliseconds) ms") {
                ready && atFirst && focused && forwardLanded && stillFocused
                    && reverseLanded && forwardElapsed < responsivenessBudget && reverseElapsed < responsivenessBudget
            }
            measurements.append(["configuredMilliseconds": milliseconds,
                                 "forwardMilliseconds": Int(forwardElapsed * 1_000),
                                 "reverseMilliseconds": Int(reverseElapsed * 1_000),
                                 "forwardFocused": forwardLanded && stillFocused,
                                 "reverseFocused": reverseLanded])
            info("  \(milliseconds) ms: 1→4 \(Int(forwardElapsed * 1_000)) ms (seen \(Int(forward.observed * 1_000)) ms); "
                + "4→1 \(Int(reverseElapsed * 1_000)) ms (seen \(Int(reverse.observed * 1_000)) ms)")
            if [0, 150, 400].contains(milliseconds) {
                _ = takeScreenshot("window_move_chain_\(milliseconds)ms")
            }
            // A failed endpoint must not poison the next duration's starting fixture.
            if !reverseLanded {
                moveSpaces.moveWindow(windowID: fixture.windowID, toDesktop: 0)
                _ = waitFor { moveSpaces.desktopIndex(forWindow: fixture.windowID) == 0 }
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: screenshotDir.appendingPathComponent("window-move-timings.json"))
        }
        _ = quickSwitch(to: 0, using: moveSpaces)
    } else {
        info("Window-move fixture: desktops=\(moveSpaces.desktopCount()) pid=\(moveFixturePID) "
            + "window=\(moveFixtureWindow?.windowID.description ?? "none") "
            + "focusable=\(moveFixture != nil) "
            + "current=\(moveSpaces.currentDesktopIndex().map(String.init) ?? "none")")
        test("Window-move chaining fixture has four desktops and a tracked TextEdit window") { false }
    }
    NSRunningApplication(processIdentifier: moveFixturePID)?.forceTerminate()
    _ = terminateDebutAndWait()
    if let moveSettingsBackup { try? moveSettingsBackup.write(to: settingsFile, options: .atomic) }
    else { try? FileManager.default.removeItem(at: settingsFile) }
}

@MainActor
func postControlArrow(_ keyCode: Int) {
    // The Dock tracks the modifier around native Mission Control shortcuts. A bare arrow
    // carrying a Control flag exercises Debut's chord match, but is not a complete physical
    // press once Debut yields it to macOS.
    postKeyDown(keyCode: CGKeyCode(kVK_Control), flags: .maskControl)
    postKeyDown(keyCode: CGKeyCode(keyCode), flags: .maskControl)
    postKeyUp(keyCode: CGKeyCode(keyCode), flags: .maskControl)
    postKeyUp(keyCode: CGKeyCode(kVK_Control), flags: [])
}

// Emulate the unmarked DockSwipe stream a physical desktop gesture produces. Every
// DockControl payload has a generic gesture envelope; omitting those is harmless while
// Debut swallows the stream, but leaves Dock with an invalid stream when Debut yields it.
// Debut's marked replacement must pass through its own tap without a second hop.
@MainActor
func postPhysicalSwipe(phase: Int64, progress: Double) {
    guard let event = CGEvent(source: nil), let envelope = CGEvent(source: nil) else { return }
    for (field, value) in [(55, Int64(30)), (110, Int64(23)), (123, Int64(1)), (132, phase)] {
        event.setIntegerValueField(CGEventField(rawValue: UInt32(field))!, value: value)
    }
    event.setDoubleValueField(CGEventField(rawValue: 139)!, value: Double(Float.leastNonzeroMagnitude))
    event.setDoubleValueField(CGEventField(rawValue: 124)!, value: progress)
    event.post(tap: .cgSessionEventTap)
    envelope.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
    envelope.post(tap: .cgSessionEventTap)
}
@MainActor
func postPhysicalSwipeGesture(progress: Double, commitDelay: TimeInterval = 0.03) {
    postPhysicalSwipe(phase: 1, progress: 0)
    wait(0.03)
    postPhysicalSwipe(phase: 2, progress: progress > 0 ? 0.2 : -0.2)
    wait(commitDelay)
    postPhysicalSwipe(phase: 2, progress: progress)
    postPhysicalSwipe(phase: 4, progress: progress)
}

/// Debut with Control-arrow and swipe interception on, and workspace isolation and previews off,
/// which is what the navigation and fullscreen-navigation scenarios exercise.
@MainActor
func launchWithFeatureControls() -> (ready: Bool, settingsBackup: Data?) {
    let settingsBackup = try? Data(contentsOf: settingsFile)
    var featureSettings = (try? settingsStore.loadSettings()) ?? AppSettings()
    featureSettings.features.controlArrows = true
    featureSettings.features.trackpadSwipes = true
    featureSettings.features.workspaceIsolation = false
    featureSettings.features.windowPreviews = false
    try? settingsStore.saveSettings(featureSettings)
    clearDiagnosticFile()
    return (waitForDebutReady(launchDebut()), settingsBackup)
}

@MainActor
func finishFeatureControls(settingsBackup: Data?) {
    _ = terminateDebutAndWait()
    if let settingsBackup { try? settingsBackup.write(to: settingsFile, options: .atomic) }
    else { try? FileManager.default.removeItem(at: settingsFile) }
}

// MARK: - Scenario runner

/// Debut's own settings store, which several groups rewrite and restore around their checks.
let settingsStore = StateStore()

/// The two TextEdit documents both runners open before the suite; every group starts with
/// exactly their windows on the first desktop.
let fixtureDocumentTitles: Set<String> = ["one.txt", "two.txt"]

/// Window IDs of the fixture documents' windows, wherever they are.
func currentFixtureWindowIDs() -> Set<CGWindowID> {
    let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return Set(windows.compactMap { window in
        guard (window[kCGWindowOwnerName as String] as? String) == "TextEdit",
              fixtureDocumentTitles.contains((window[kCGWindowName as String] as? String) ?? "")
        else { return nil }
        return (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    })
}

/// Puts the shared fixture back: one window for each fixture document on the first desktop, and
/// no other TextEdit instance. Groups close fixture windows (dismissal), park them on other
/// desktops (startup discovery) and launch their own instances (the move sweep); a reordered run
/// otherwise handed the next group an emptied instance, which opened an untitled window when
/// activated, or a window parked elsewhere, which changed the drop scenario's source space.
@MainActor
func restoreFixtureWindows() -> Bool {
    let spaces = SpaceService()
    // Only windows on a desktop count. A closed document leaves an ordered-out entry with its old
    // title and no desktop; counting that kept an emptied TextEdit alive, and activating it later
    // opened an untitled window that a fullscreen scenario then took for the fixture.
    func fixtureWindows() -> [(windowID: CGWindowID, pid: pid_t, title: String)] {
        let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var kept: [String: (windowID: CGWindowID, pid: pid_t, title: String)] = [:]
        for window in windows {
            guard (window[kCGWindowOwnerName as String] as? String) == "TextEdit",
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let title = window[kCGWindowName as String] as? String,
                  fixtureDocumentTitles.contains(title),
                  let windowID = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let desktop = spaces.desktopIndex(forWindow: windowID)
            else { continue }
            // One window per document, preferring the one already on the first desktop.
            if let existing = kept[title], spaces.desktopIndex(forWindow: existing.windowID) == 0 || desktop != 0 {
                continue
            }
            kept[title] = (windowID, pid, title)
        }
        return Array(kept.values)
    }
    // Every placed copy of a fixture document, not just the one kept below. A second copy doubles
    // every card the next group counts, so restoration has not happened while one survives.
    func placedFixtureCopies() -> [(windowID: CGWindowID, pid: pid_t, title: String, desktop: Int)] {
        (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []).compactMap { window in
            guard (window[kCGWindowOwnerName as String] as? String) == "TextEdit",
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let title = window[kCGWindowName as String] as? String,
                  fixtureDocumentTitles.contains(title),
                  let windowID = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let desktop = spaces.desktopIndex(forWindow: windowID)
            else { return nil }
            return (windowID, pid, title, desktop)
        }
    }
    func describe(_ copies: [(windowID: CGWindowID, pid: pid_t, title: String, desktop: Int)]) -> String {
        copies.map { "\($0.title)=\($0.windowID)/pid\($0.pid)@\($0.desktop)" }.joined(separator: " ")
    }
    guard let fixtureDirectory = environment["DEBUT_E2E_FIXTURE_DIR"] else {
        info("Base state: DEBUT_E2E_FIXTURE_DIR is unset; left TextEdit as it was")
        return false
    }
    func restoreFromSnapshot() -> Bool {
        var fixtures = fixtureWindows()
        // Keep every fixture from one process when one holds them all. Keeping each document from a
        // different process terminates neither, and both processes' copies survive.
        let copiesByPID = Dictionary(grouping: placedFixtureCopies(), by: \.pid)
        if let keeper = copiesByPID
            .filter({ Set($0.value.map(\.title)) == fixtureDocumentTitles })
            .max(by: { first, second in
                first.value.filter { $0.desktop == 0 }.count < second.value.filter { $0.desktop == 0 }.count
            }) {
            fixtures = fixtureDocumentTitles.sorted().compactMap { title in
                let copies = keeper.value.filter { $0.title == title }
                return (copies.first { $0.desktop == 0 } ?? copies.first)
                    .map { (windowID: $0.windowID, pid: $0.pid, title: $0.title) }
            }
        }
        let fixturePIDs = Set(fixtures.map(\.pid))
        for application in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
        where !fixturePIDs.contains(application.processIdentifier) {
            application.forceTerminate()
        }
        let missing = fixtureDocumentTitles.subtracting(fixtures.map(\.title))
        for title in missing.sorted() {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            // A force-quit TextEdit restores its old windows on the next launch unless told not to.
            open.arguments = [
                "-na", "TextEdit", URL(fileURLWithPath: fixtureDirectory).appendingPathComponent(title).path,
                "--args", "-ApplePersistenceIgnoreState", "YES",
            ]
            try? open.run()
            open.waitUntilExit()
        }
        if !missing.isEmpty {
            _ = waitFor(timeout: 10) { Set(fixtureWindows().map(\.title)) == fixtureDocumentTitles }
            fixtures = fixtureWindows()
            // A just-launched app's Accessibility server stays silent for up to ~3s, and every group
            // reads the fixture through it; Debut's own focus probe included.
            _ = waitFor(timeout: 10) {
                fixtures.allSatisfy { fixture in
                    var windows: CFTypeRef?
                    let application = AXUIElementCreateApplication(fixture.pid)
                    AXUIElementSetMessagingTimeout(application, 0.5)
                    return AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) == .success
                        && !((windows as? [AXUIElement]) ?? []).isEmpty
                }
            }
        }
        for fixture in fixtures where spaces.desktopIndex(forWindow: fixture.windowID) != 0 {
            spaces.moveWindow(windowID: fixture.windowID, toDesktop: 0)
        }
        let restored = waitFor {
            Set(fixtures.map(\.title)) == fixtureDocumentTitles
                && fixtures.allSatisfy { spaces.desktopIndex(forWindow: $0.windowID) == 0 }
                && placedFixtureCopies().count == fixtureDocumentTitles.count
        }
        if placedFixtureCopies().count != fixtureDocumentTitles.count {
            info("Base state: placed fixture copies are not one per document: \(describe(placedFixtureCopies()))")
        }
        if !restored || !missing.isEmpty {
            info("Base state: fixtures " + fixtures.map {
                "\($0.title)=\($0.windowID)@\(spaces.desktopIndex(forWindow: $0.windowID).map(String.init) ?? "none")"
            }.joined(separator: " ") + " reopened=\(missing.sorted())")
        }
        return restored
    }
    // A document closed moments before, such as by the selected-window dismissal group, can still
    // report its desktop in restoreFromSnapshot's first snapshot and lose it while that call waits.
    // It counted as present, so nothing reopened it; a second snapshot sees it missing.
    return restoreFromSnapshot() || restoreFromSnapshot()
}

/// Returns the session to the state every group starts from: no overlay, overview or held
/// modifier, the fixture windows on the first desktop, and that desktop showing. Debut's own
/// state is each scenario's precondition.
@MainActor
func restoreBaseState() -> Bool {
    if systemWindowOverviewActive() {
        info("  Overview reported before any input: \(systemOverviewMarkers())")
        _ = takeScreenshot("base_state_before_input")
    }
    postKeyDown(keyCode: CGKeyCode(kVK_Escape))
    postKeyUp(keyCode: CGKeyCode(kVK_Escape))
    postFlagsChanged(flags: [])
    // A pointer left at the top edge holds macOS 27's desktop bar, and Mission Control with it,
    // open through every dismissal; an earlier pointer journey can leave it there.
    let screen = CGDisplayBounds(CGMainDisplayID())
    postMouseMove(to: CGPoint(x: screen.maxX - 4, y: screen.maxY - 4))
    let overviewClosed = dismissSystemWindowOverview()
    let fixturesRestored = restoreFixtureWindows()
    _ = SpaceService().switchToDesktop(index: 0)
    let onFirstDesktop = waitFor { SpaceService().currentDesktopIndex() == 0 }
    wait(0.5)
    if !(overviewClosed && fixturesRestored && onFirstDesktop) {
        info("Base state: overviewClosed=\(overviewClosed) fixturesRestored=\(fixturesRestored) "
            + "firstDesktop=\(onFirstDesktop)")
        if !overviewClosed {
            info("  Overview markers: \(systemOverviewMarkers())")
            _ = takeScreenshot("base_state_overview_open")
        }
    }
    return overviewClosed && fixturesRestored && onFirstDesktop
}

/// Puts Debut in the state a scenario expects before it starts.
@MainActor
func satisfyDebutPrecondition(_ precondition: DebutPrecondition) -> Bool {
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: debutBundleID).isEmpty
    switch precondition {
    case .running where !running:
        clearDiagnosticFile()
        guard waitForDebutReady(launchDebut()) else { return false }
        // Ready is not settled: the legacy order handed these scenarios a Debut that had been
        // running for minutes, with previews for the cards it lays out. Wait for those rather
        // than for a fixed interval.
        _ = waitFor(timeout: 8) {
            let state = readState()
            guard !previewsDisabled, let windows = Int(state["windowsInActiveSpace"] ?? "") else { return true }
            return (Int(state["windowPreviewCount"] ?? "") ?? 0) >= windows
        }
        return true
    case .stopped where running:
        return terminateDebutAndWait()
    default:
        return true
    }
}

@MainActor
func runSelectedScenarios(bodies: [String: @MainActor () -> Void]) {
    let catalogIDs = Set(e2eScenarioCatalog.map(\.id))
    let bodyIDs = Set(bodies.keys)
    guard catalogIDs == bodyIDs else {
        fail("Scenario catalog and bodies disagree: catalog-only \(catalogIDs.subtracting(bodyIDs).sorted()), "
            + "body-only \(bodyIDs.subtracting(catalogIDs).sorted())")
        exit(1)
    }
    var groups: [E2EGroup]?
    var scenarios: [String]?
    if case .suite(let selectedGroups, let selectedScenarios)? = e2eInvocation {
        groups = selectedGroups
        scenarios = selectedScenarios
    }
    let planned = plannedScenarios(groups: groups, scenarios: scenarios)
    var previousGroup: E2EGroup?
    for scenario in planned {
        currentScenario = scenario.id
        currentGroup = scenario.group.rawValue
        // Groups never inherit each other's leftovers, in the full order or any other.
        let baseRestored = previousGroup == nil || previousGroup == scenario.group || restoreBaseState()
        if !baseRestored || !satisfyDebutPrecondition(scenario.debut) {
            fail("\(scenario.group.rawValue)/\(scenario.id): its starting state could not be established")
            failCount += 1
            totalCount += 1
            recordScenario(scenario, status: "setup_failed")
            continue
        }
        previousGroup = scenario.group
        recordScenario(scenario, status: "ran")
        bodies[scenario.id]?()
    }
    currentScenario = ""
    currentGroup = ""
    for scenario in e2eScenarioCatalog where !planned.contains(where: { $0.id == scenario.id }) {
        recordScenario(scenario, status: "not_selected")
    }
}

// Every scenario body, keyed by its catalog ID; runSelectedScenarios refuses a mismatch.
let scenarioBodies: [String: @MainActor () -> Void] = [
    "baseline": scenario_baseline,
    "system-overviews": scenario_system_overviews,
    "space-switch": scenario_space_switch,
    "overlay-keyboard": scenario_overlay_keyboard,
    "overlay-pointer": scenario_overlay_pointer,
    "window-drop": scenario_window_drop,
    "overlay-keyboard-move": scenario_overlay_keyboard_move,
    "overlay-fullscreen": scenario_overlay_fullscreen,
    "custom-activation": scenario_custom_activation,
    "navigation-controls": scenario_navigation_controls,
    "fullscreen-navigation": scenario_fullscreen_navigation,
    "system-duration-transition": scenario_system_duration_transition,
    "prepared-arrival": scenario_prepared_arrival,
    "native-retarget": scenario_native_retarget,
    "desktop-management": scenario_desktop_management,
    "onboarding-journey": scenario_onboarding_journey,
    "settings-chrome": scenario_settings_chrome,
    "selected-window-dismissal": scenario_selected_window_dismissal,
    "recycled-window-id": scenario_recycled_window_id,
    "startup-discovery": scenario_startup_discovery,
    "launch-focus-and-resize": scenario_launch_focus_and_resize,
    "slow-focus-app": scenario_slow_focus_app,
    "hung-launch": scenario_hung_launch,
    "stopped-app-window-actions": scenario_stopped_app_window_actions,
    "held-key-across-overlay": scenario_held_key_across_overlay,
    "blocked-shortcuts": scenario_blocked_shortcuts,
    "click-to-key-switch": scenario_click_to_key_switch,
    "move-duration-sweep": scenario_move_duration_sweep,
    "held-window-quick-switch": scenario_held_window_quick_switch,
]

runSelectedScenarios(bodies: scenarioBodies)

// --- Summary ---
header("Results")
print("")
print("  \(passCount)/\(totalCount) passed, \(skipCount) skipped, \(failCount) failed")
print("")
info("Screenshots saved to: \(screenshotDir.path)")
print("")

exit(Int32(failCount > 0 ? 1 : 0))
