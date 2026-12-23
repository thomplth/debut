import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import DebutCore

/// The two verdicts that park an assigned window on evidence the window server volunteers,
/// rather than on Accessibility's classification of it.
enum ParkVerdict: Sendable {
    case parented
    case disqualified
    case orderedOut
}

final class MockProcessExitMonitor: ProcessExitMonitoring, @unchecked Sendable {
    private(set) var monitoredPIDs: Set<pid_t> = []
    private(set) var cancelledPIDs: [pid_t] = []
    private var handlers: [pid_t: @Sendable (pid_t) -> Void] = [:]

    func startMonitoring(pid: pid_t, onExit: @escaping @Sendable (pid_t) -> Void) {
        guard handlers[pid] == nil else { return }
        monitoredPIDs.insert(pid)
        handlers[pid] = onExit
    }

    func stopMonitoring(pid: pid_t) {
        monitoredPIDs.remove(pid)
        handlers.removeValue(forKey: pid)
        cancelledPIDs.append(pid)
    }

    func stopMonitoringAll() {
        for pid in monitoredPIDs {
            stopMonitoring(pid: pid)
        }
    }

    func emitExit(pid: pid_t) {
        handlers[pid]?(pid)
    }
}

final class DeferredFocusProbe: @unchecked Sendable {
    typealias Completion = @Sendable (CGWindowID?) -> Void

    private let lock = NSLock()
    private var pending: [(pid_t, Completion)] = []

    func schedule(pid: pid_t, completion: @escaping Completion) {
        lock.withLock { pending.append((pid, completion)) }
    }

    func resolve(pid: pid_t, windowID: CGWindowID?) {
        let completion: Completion? = lock.withLock {
            guard let index = pending.firstIndex(where: { $0.0 == pid }) else { return nil }
            return pending.remove(at: index).1
        }
        completion?(windowID)
    }

    /// Answers the most recent probe first, as a worker can when the earlier AX read blocks.
    func resolveLast(pid: pid_t, windowID: CGWindowID?) {
        let completion: Completion? = lock.withLock {
            guard let index = pending.lastIndex(where: { $0.0 == pid }) else { return nil }
            return pending.remove(at: index).1
        }
        completion?(windowID)
    }
}

/// Holds activation snapshot captures, the way production holds them on the WindowServer lane.
final class DeferredActivationSnapshotCapture: @unchecked Sendable {
    private var pending: [() -> Void] = []

    var pendingCount: Int { pending.count }

    func schedule(
        capture: @escaping @Sendable () -> WindowDiscoveryService.ActivationSnapshot,
        apply: @escaping @Sendable (WindowDiscoveryService.ActivationSnapshot) -> Void
    ) {
        pending.append { apply(capture()) }
    }

    func runFirst() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()()
    }
}

/// Holds discovery reads, the way production holds them on an external-call lane. Running one
/// performs its cross-process read, then the main-queue step that read handed back.
final class DeferredDiscoveryRead: @unchecked Sendable {
    private var pending: [@Sendable () -> @Sendable () -> Void] = []

    var pendingCount: Int { pending.count }

    func schedule(_ read: @escaping @Sendable () -> @Sendable () -> Void) {
        pending.append(read)
    }

    func runAll() {
        while !pending.isEmpty {
            pending.removeFirst()()()
        }
    }
}

final class DeferredWindowCreationRetryScheduler: @unchecked Sendable {
    private(set) var delays: [TimeInterval] = []
    private var pending: [() -> Void] = []

    func schedule(delay: TimeInterval, work: @escaping () -> Void) {
        delays.append(delay)
        pending.append(work)
    }

    func runNext() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()()
    }

    func runAll() {
        while !pending.isEmpty { runNext() }
    }
}

final class FrontmostPIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?

    init(_ pid: pid_t?) {
        self.pid = pid
    }

    func read() -> pid_t? {
        lock.withLock { pid }
    }

    func write(_ pid: pid_t?) {
        lock.withLock { self.pid = pid }
    }
}

@Suite("WindowDiscoveryService")
struct WindowDiscoveryServiceTests {
    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutWindowDiscoveryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func durableDiagnosticEvents(in directory: URL) -> [[String: String]] {
        let url = directory.appendingPathComponent("diagnostic.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: String]
        }
    }

    private func recentDiagnosticEvents(in directory: URL) -> [[String: String]] {
        let url = directory.appendingPathComponent("diagnostic.json")
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return snapshot["events"] as? [[String: String]] ?? []
    }

    private func liveWindow(_ windowID: CGWindowID, ownerPID: pid_t = 10) -> WindowInfo {
        WindowInfo(
            windowID: windowID,
            ownerBundleID: "notion.id",
            ownerName: "Notion",
            ownerPID: ownerPID,
            title: "Window \(windowID)",
            bounds: .zero,
            isOnScreen: true
        )
    }

    @Test("At startup the front app's focused window is probed, not left to the next activation")
    func startupProbesFrontAppFocus() throws {
        // Two visible windows of the front app make its bundle ambiguous, so only the AX probe can
        // say which one has focus. Without a startup probe, Debut learned nothing until the user
        // activated another app, and a fullscreen entry in the meantime went unnoticed.
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1, ownerPID: 10), liveWindow(2, ownerPID: 10)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 2 },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .armed }
        var sources: [FrontmostAppObservationSource] = []
        service.onFrontmostAppChanged = { _, source in sources.append(source) }
        var activation: RuntimeWindowSnapshot?
        service.onAppActivated = { activation = $0 }

        service.seedFrontmostApp(AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false))

        #expect(activation?.focusedWindowID == 2)
        #expect(sources == [.startupSnapshot])
    }

    @Test("Without an AX answer, activation infers the app's front window on the showing desktop")
    func activationFallbackSkipsWindowsOnHiddenDesktops() {
        // Dia often answers the focus probe with nothing. CGWindowList orders every desktop's
        // windows together, so its first window can sit on a desktop that is not showing; the
        // controller then defers that activation for a desktop change that never comes, and the
        // app the user left stays at the head of the MRU (KHA-843).
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 27_155, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(119_138, ownerPID: 27_155),
            liveWindow(119_139, ownerPID: 27_155),
            liveWindow(119_136, ownerPID: 27_155),
        ]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 1)
        spaces.windowDesktops = [119_138: 0, 119_139: 1, 119_136: 1]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        service.armingOverride = { _, _ in .armed }
        var activated: [(CGWindowID, WindowActivationEvidence)] = []
        service.onWindowActivated = { activated.append(($0, $1)) }

        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 27_155, isHidden: false)
        )

        #expect(activated.map(\.0) == [119_139])
        #expect(activated.map(\.1) == [.inferredFromWindowOrder])
    }

    @Test("Without an AX answer, activation credits the app's window in front on screen over listing order")
    func activationFallbackPrefersOnScreenFrontWindow() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 4_433, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(76_509, ownerPID: 4_433),
            liveWindow(59_667, ownerPID: 4_433),
        ]
        windowService.visibleFrontWindowID = 59_667
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .armed }
        var activated: [(CGWindowID, WindowActivationEvidence)] = []
        service.onWindowActivated = { activated.append(($0, $1)) }

        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 4_433, isHidden: false)
        )

        #expect(activated.map(\.0) == [59_667])
        #expect(activated.map(\.1) == [.observed])
    }

    @Test("An activation whose AX answer names a live window credits that window as observed")
    func activationWithAccessibilityAnswerIsReported() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 27_155, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(119_138, ownerPID: 27_155),
            liveWindow(119_139, ownerPID: 27_155),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 119_139 },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .armed }
        var activated: [(CGWindowID, WindowActivationEvidence)] = []
        service.onWindowActivated = { activated.append(($0, $1)) }

        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 27_155, isHidden: false)
        )

        #expect(activated.map(\.0) == [119_139])
        #expect(activated.map(\.1) == [.observed])
    }

    @Test("Debut in front at startup is seeded without probing itself")
    func startupDoesNotProbeDebut() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            focusedWindowProvider: { _ in 7 },
            processExitMonitor: MockProcessExitMonitor()
        )
        var fronts: [String?] = []
        service.onFrontmostAppChanged = { bundleID, _ in fronts.append(bundleID) }
        var activated = false
        service.onAppActivated = { _ in activated = true }

        service.seedFrontmostApp(AppInfo(bundleID: "com.thomplth.Debut", name: "Debut", pid: 42, isHidden: false))
        service.seedFrontmostApp(nil)

        #expect(fronts == ["com.thomplth.Debut", nil])
        #expect(!activated)
    }

    @Test("Activation reconciles the early focus sample before publishing focus")
    func activationReconcilesBeforePublishingFocus() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2), liveWindow(3), liveWindow(4)]
        windowService.allWindowIDList = [1, 2, 3, 4, 99]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 4 },
            processExitMonitor: MockProcessExitMonitor()
        )
        var callbackOrder: [String] = []
        var snapshotWindowIDs: Set<CGWindowID> = []
        var snapshotAllWindowIDs: Set<CGWindowID>?
        var snapshotFocusedWindowID: CGWindowID?
        service.onFrontmostAppChanged = { bundleID, _ in
            callbackOrder.append("app:\(bundleID ?? "nil")")
        }
        service.onWindowActivated = { _, _ in callbackOrder.append("focus") }
        service.onAppActivated = { snapshot in
            callbackOrder.append("snapshot")
            snapshotWindowIDs = Set(snapshot.liveWindows.map(\.windowID))
            snapshotAllWindowIDs = snapshot.allWindowIDs
            snapshotFocusedWindowID = snapshot.focusedWindowID
        }

        service.handleAppActivation(AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false))

        #expect(callbackOrder == ["app:notion.id", "snapshot", "focus"])
        #expect(snapshotWindowIDs == [1, 2, 3, 4])
        #expect(snapshotAllWindowIDs == [1, 2, 3, 4, 99])
        #expect(snapshotFocusedWindowID == 4)
    }

    @Test("Only sheets and modal or dialog windows request system attention")
    func systemAttentionClassification() {
        #expect(WindowDiscoveryService.isSystemAttentionAXWindow(
            role: kAXSheetRole as String,
            subrole: kAXUnknownSubrole as String,
            isModal: false
        ))
        #expect(WindowDiscoveryService.isSystemAttentionAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))
        #expect(WindowDiscoveryService.isSystemAttentionAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: true
        ))
        #expect(!WindowDiscoveryService.isSystemAttentionAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
    }

    @Test("A standard window creation is discovered and focused without another app activation")
    func standardWindowCreationIsDiscoveredImmediately() throws {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 22_502, isHidden: false),
        ]
        windowService.windowList = [liveWindow(116_040, ownerPID: 22_502)]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        spaces.windowDesktops = [116_040: 0]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 116_040 },
            frontmostPIDProvider: { 22_502 },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        service.armingOverride = { _, _ in .armed }
        var snapshots: [RuntimeWindowSnapshot] = []
        var activatedWindowIDs: [CGWindowID] = []
        service.onWindowCreated = { snapshots.append($0) }
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 116_040,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))

        let snapshot = try #require(snapshots.first)
        #expect(snapshot.liveWindows.map(\.windowID) == [116_040])
        #expect(snapshot.desktopIndexes == [116_040: 0])
        #expect(activatedWindowIDs == [116_040])
        #expect(service.diagnosticTrackingSnapshot.knownWindowIDs == [116_040])
    }

    @Test("A standard creation retries until Core Graphics and the desktop can resolve it")
    func standardWindowCreationRetriesUntilReady() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 22_502, isHidden: false),
        ]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 116_040 },
            frontmostPIDProvider: { 22_502 },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.spaceSwitcher = spaces
        service.armingOverride = { _, _ in .armed }
        service.windowCreationRetryScheduler = retry.schedule
        var snapshots: [RuntimeWindowSnapshot] = []
        service.onWindowCreated = { snapshots.append($0) }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 116_040,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        #expect(snapshots.isEmpty)
        #expect(retry.delays.count == 1)

        windowService.windowList = [liveWindow(116_040, ownerPID: 22_502)]
        spaces.windowDesktops = [116_040: 0]
        retry.runNext()
        reporter.flush()

        #expect(snapshots.count == 1)
        #expect(retry.delays == [WindowDiscoveryService.windowCreationRetryDelays[0]])
        let attempts = recentDiagnosticEvents(in: directory).filter {
            $0["event"] == "window_creation_detection_attempted"
        }
        #expect(attempts.map { $0["result"] } == ["window_not_listed", "detected"])
        #expect(attempts.first?["refusal"] == "absent")
    }

    // KHA-1046. Over 48 hours, retries 2-5 never found a window: 135 creations, almost all
    // non-modal AXDialog popups, exhausted every retry and never appeared anywhere later. A
    // window the window server attaches to another, or puts on a non-application layer, stays
    // that way, so the probe ends on the first such answer instead of sweeping four more times.
    @Test("A creation the window server refuses for good is not retried",
          arguments: [WindowListingRefusal.parented, .nonApplicationLayer])
    func finallyRefusedCreationIsNotRetried(refusal: WindowListingRefusal) throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.listingRefusals = [143_677: refusal]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.spaceSwitcher = MockSpaceSwitcher(desktops: 2, current: 0)
        service.windowCreationRetryScheduler = retry.schedule

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 143_677,
            ownerPID: 44_685,
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))
        reporter.flush()

        #expect(retry.delays.isEmpty)
        let attempts = durableDiagnosticEvents(in: directory).filter {
            $0["event"] == "window_creation_detection_attempted" && $0["windowID"] == "143677"
        }
        #expect(attempts.compactMap { $0["result"] }.last == "window_server_refused")
        #expect(attempts.last?["refusal"] == refusal.rawValue)
    }

    // Listed but refused on evidence that can still change — no desktop yet, too small while
    // it lays out — keeps the bounded retries, like a window Core Graphics has not listed yet.
    @Test("A creation refused only on changeable evidence is still retried")
    func changeablyRefusedCreationIsRetried() {
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.listingRefusals = [143_677: .unadmitted]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.windowCreationRetryScheduler = retry.schedule

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 143_677,
            ownerPID: 44_685,
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))

        #expect(retry.delays.count == 1)
    }

    // Dia emits AXWindowCreated for short-lived internal surfaces that look like full-size,
    // layer-0 windows to Core Graphics but remain AXUnknown and untitled. Window 122707 was
    // admitted to Stage 1 on 2026-09-14 even though Dia had only one real browser window; it
    // could not be focused and vanished thirteen seconds later. AXUnknown is inconclusive in
    // full discovery and cannot become positive evidence merely because a creation event fired.
    @Test("An AX-unknown creation is not published as a standard window")
    func unknownWindowCreationRemainsUnadmitted() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.windowList = [WindowInfo(
            windowID: 122_707,
            ownerBundleID: "company.thebrowser.dia",
            ownerName: "Dia",
            ownerPID: 22_502,
            title: "",
            bounds: CGRect(x: 0, y: 0, width: 2469, height: 1440),
            isOnScreen: true
        )]
        let spaces = MockSpaceSwitcher(desktops: 4, current: 0)
        spaces.windowDesktops = [122_707: 0]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.spaceSwitcher = spaces
        service.windowCreationRetryScheduler = retry.schedule
        var snapshots: [RuntimeWindowSnapshot] = []
        service.onWindowCreated = { snapshots.append($0) }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 122_707,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXUnknownSubrole as String,
            isModal: false
        ))
        retry.runAll()
        reporter.flush()

        #expect(snapshots.isEmpty)
        #expect(service.diagnosticTrackingSnapshot.knownWindowIDs.isEmpty)
        let attempts = recentDiagnosticEvents(in: directory).filter {
            $0["event"] == "window_creation_detection_attempted"
        }
        #expect(attempts.map { $0["result"] } == Array(
            repeating: "ax_classification_pending",
            count: WindowDiscoveryService.windowCreationRetryDelays.count + 1
        ))
    }

    // KHA-789: the creation probe held a transient Dia surface back, but a desktop-change scan
    // running during the probe admitted the same window to Desktop 1 regardless. It could be
    // focused for 19 s before it vanished and left a dormant assignment behind.
    private func pendingDiaFixture(diagnosticReporter: DiagnosticReporter = .shared) -> (
        WindowDiscoveryService, MockWindowService, DeferredWindowCreationRetryScheduler
    ) {
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.windowList = [
            WindowInfo(
                windowID: 82_256,
                ownerBundleID: "company.thebrowser.dia",
                ownerName: "Dia",
                ownerPID: 69_928,
                title: "",
                bounds: CGRect(x: 0, y: 0, width: 2469, height: 1440),
                isOnScreen: true
            ),
            liveWindow(7, ownerPID: 69_928),
        ]
        windowService.allWindowIDList = [82_256, 7]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        spaces.windowDesktops = [82_256: 0, 7: 0]
        // A deterministic focus answer keeps activation synchronous; the production probe
        // publishes its snapshot later on the main queue, after the assertions have run.
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: diagnosticReporter
        )
        service.spaceSwitcher = spaces
        service.windowCreationRetryScheduler = retry.schedule
        return (service, windowService, retry)
    }

    private static let unknownDiaSurface = AXWindowCreationMetadata(
        windowID: 82_256,
        ownerPID: 69_928,
        role: kAXWindowRole as String,
        subrole: kAXUnknownSubrole as String,
        isModal: false
    )

    @Test("Every discovery path tells the reconciler who owns each listed window")
    func discoveryPathsCarryWindowOwners() {
        let (service, windowService, _) = pendingDiaFixture()
        windowService.allWindowOwnerPIDList = [110: 1024]
        var refreshed: [CGWindowID: pid_t]?
        var activated: [CGWindowID: pid_t]?
        service.onDesktopsChanged = { refreshed = $0.windowOwnerPIDs }
        service.onAppActivated = { activated = $0.windowOwnerPIDs }

        service.refreshDesktopAssignments()
        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 69_928, isHidden: false)
        )

        #expect(refreshed == [110: 1024])
        #expect(activated == [110: 1024])
    }

    @Test("Scans during a pending AX-unknown creation probe do not admit the window")
    func scansDuringPendingProbeRefuseWindow() {
        let (service, _, _) = pendingDiaFixture()
        var refreshed: [CGWindowID] = []
        var activated: [CGWindowID] = []
        service.onDesktopsChanged = { refreshed = $0.liveWindows.map(\.windowID) }
        service.onAppActivated = { activated = $0.liveWindows.map(\.windowID) }

        service.handleWindowCreated(Self.unknownDiaSurface)
        service.refreshDesktopAssignments()
        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 69_928, isHidden: false)
        )
        var manager = SpaceManager()
        manager.reconcileSpaceStacks(with: .synthetic(desktopCount: 2))
        service.reconcileWindows(&manager)

        #expect(refreshed == [7])
        #expect(activated == [7])
        #expect(manager.spaceContainingWindow(windowID: 82_256) == nil)
        #expect(!manager.dormantWindowAssignments.contains { $0.window.windowID == 82_256 })
        #expect(manager.spaceContainingWindow(windowID: 7) != nil)
    }

    // KHA-1044. The new window's app is busy creating it, so these reads used the ~6s default
    // and held the main queue for up to 8.2s. Each element is bounded before it is asked, and
    // the first read that times out ends the attempt rather than paying for the rest.
    @Test("Creation metadata bounds every element it asks and stops at the first timeout")
    func creationMetadataReadsAreBounded() {
        let created = AXUIElementCreateApplication(91_001)
        let focused = AXUIElementCreateApplication(91_002)
        var timeouts: [(pid_t, Float)] = []
        var reads: [(pid_t, String)] = []
        let reader = WindowDiscoveryService.AXCreationReader(
            setTimeout: { element, seconds in
                var pid: pid_t = 0
                AXUIElementGetPid(element, &pid)
                timeouts.append((pid, seconds))
            },
            copy: { element, attribute in
                var pid: pid_t = 0
                AXUIElementGetPid(element, &pid)
                reads.append((pid, attribute))
                switch (pid, attribute) {
                case (91_001, kAXRoleAttribute): return (.success, kAXApplicationRole as CFString)
                case (91_001, kAXFocusedWindowAttribute): return (.success, focused)
                default: return (.cannotComplete, nil)
                }
            }
        )

        #expect(WindowDiscoveryService.windowCreationMetadata(for: created, reader: reader) == .unanswered)
        let bound = AccessibilityWindowService.sweepReadTimeout
        #expect(timeouts.map(\.0) == [91_001, 91_002])
        #expect(timeouts.allSatisfy { $0.1 == bound })
        #expect(reads.map(\.0) == [91_001, 91_001, 91_002])
        #expect(reads.map(\.1) == [
            kAXRoleAttribute, kAXFocusedWindowAttribute, kAXRoleAttribute,
        ])
    }

    @Test("A creation element that times out at once is asked nothing else")
    func creationMetadataStopsAtFirstTimeout() {
        var reads: [String] = []
        let reader = WindowDiscoveryService.AXCreationReader(
            setTimeout: { _, _ in },
            copy: { _, attribute in
                reads.append(attribute)
                return (.cannotComplete, nil)
            }
        )

        #expect(WindowDiscoveryService.windowCreationMetadata(
            for: AXUIElementCreateApplication(91_001),
            reader: reader
        ) == .unanswered)
        #expect(reads == [kAXRoleAttribute])
    }

    @Test("A destroyed creation element reads as destroyed and is asked nothing else")
    func creationMetadataReportsDestroyedElement() {
        var reads: [String] = []
        let reader = WindowDiscoveryService.AXCreationReader(
            setTimeout: { _, _ in },
            copy: { _, attribute in
                reads.append(attribute)
                return (.invalidUIElement, nil)
            }
        )

        #expect(WindowDiscoveryService.windowCreationMetadata(
            for: AXUIElementCreateApplication(91_001),
            reader: reader
        ) == .destroyed)
        #expect(reads == [kAXRoleAttribute])
    }

    @Test("An AX-unknown creation whose element dies stays refused after the probe")
    func creationWhoseElementDiesStaysRefused() {
        let (service, _, retry) = pendingDiaFixture()
        var reads = 0
        service.handleWindowCreated(resolvingMetadata: {
            reads += 1
            return reads < 5 ? Self.unknownDiaSurface : nil
        })
        retry.runAll()
        var refreshed: [CGWindowID] = []
        service.onDesktopsChanged = { refreshed = $0.liveWindows.map(\.windowID) }

        service.refreshDesktopAssignments()

        #expect(refreshed == [7])
        #expect(service.isAdmissionRefused(windowID: 82_256, ownerPID: 69_928))
        #expect(!service.isRetired(windowID: 82_256, ownerPID: 69_928))

        // A new creation event for the same identity is a new lifetime and is probed afresh.
        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 82_256,
            ownerPID: 69_928,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        #expect(!service.isAdmissionRefused(windowID: 82_256, ownerPID: 69_928))
    }

    @Test("An AX-unknown creation whose element is destroyed is refused without further reads")
    func destroyedUnknownCreationSettlesAtOnce() {
        let (service, _, retry) = pendingDiaFixture()
        var reads = 0
        service.handleWindowCreated(resolvingRead: {
            reads += 1
            return reads == 1 ? .resolved(Self.unknownDiaSurface) : .destroyed
        })
        retry.runAll()

        #expect(reads == 2)
        #expect(retry.delays == [WindowDiscoveryService.windowCreationRetryDelays[0]])
        #expect(service.isAdmissionRefused(windowID: 82_256, ownerPID: 69_928))
    }

    @Test("A creation already destroyed at the first read is settled without retries")
    func creationDestroyedAtFirstReadIsNotRetried() {
        let (service, _, retry) = pendingDiaFixture()
        var reads = 0
        service.handleWindowCreated(resolvingRead: {
            reads += 1
            return .destroyed
        })
        retry.runAll()

        #expect(reads == 1)
        #expect(retry.delays.isEmpty)
    }

    @Test("A creation read the app leaves unanswered is still retried")
    func unansweredCreationReadIsRetried() {
        let (service, _, retry) = pendingDiaFixture()
        var reads = 0
        service.handleWindowCreated(resolvingRead: {
            reads += 1
            return .unanswered
        })
        retry.runAll()

        #expect(reads == WindowDiscoveryService.windowCreationRetryDelays.count + 1)
    }

    @Test("Creation attempts that lead to a retry stay out of the durable log, outcomes do not")
    func retriedCreationAttemptsAreNotDurable() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let (service, _, retry) = pendingDiaFixture(diagnosticReporter: reporter)
        var reads = 0
        service.handleWindowCreated(resolvingRead: {
            reads += 1
            return reads == 1 ? .resolved(Self.unknownDiaSurface) : .destroyed
        })
        retry.runAll()
        reporter.flush()

        let durable = durableDiagnosticEvents(in: directory).map { $0["event"] ?? "" }
        #expect(!durable.contains("window_creation_detection_attempted"))
        let failure = durableDiagnosticEvents(in: directory).first {
            $0["event"] == "window_creation_detection_failed"
        }
        #expect(failure?["reason"] == "ax_element_destroyed")
        #expect(failure?["attempts"] == "2")
        #expect(durable.contains("window_creation_refused"))
        let recent = recentDiagnosticEvents(in: directory).map { $0["event"] ?? "" }
        #expect(recent.filter { $0 == "window_creation_detection_attempted" }.count == 2)
    }

    // Phoenix Slides' borderless viewer is a real window that stays AXUnknown for life. Its AX
    // element keeps resolving, which is what separates it from a surface that died.
    @Test("A persistent AX-unknown window is admitted by later scans once its probe ends")
    func persistentUnknownWindowAdmittedAfterProbe() {
        let (service, _, retry) = pendingDiaFixture()
        service.handleWindowCreated(Self.unknownDiaSurface)
        retry.runAll()
        var refreshed: [CGWindowID] = []
        service.onDesktopsChanged = { refreshed = $0.liveWindows.map(\.windowID) }

        service.refreshDesktopAssignments()

        #expect(Set(refreshed) == [82_256, 7])
        #expect(!service.isAdmissionRefused(windowID: 82_256, ownerPID: 69_928))
    }

    // Main-actor isolated: the publish hops to the main queue, so only a body running on main
    // guarantees the creation below lands first. Off main, a loaded CPU let it race (KHA-1063).
    @Test("A background refresh captured before a creation event cannot publish the window")
    @MainActor
    func backgroundRefreshHonoursLaterCreationHold() async {
        let (service, _, _) = pendingDiaFixture()

        await confirmation("desktop snapshot published") { published in
            await withCheckedContinuation { continuation in
                service.onDesktopsChanged = { snapshot in
                    #expect(snapshot.liveWindows.map(\.windowID) == [7])
                    #expect(snapshot.desktopLocations.keys.sorted() == [7])
                    published()
                    continuation.resume()
                }
                service.refreshDesktopAssignmentsInBackground()
                // Delivered on this turn, so before the background answer is published.
                service.handleWindowCreated(Self.unknownDiaSurface)
            }
        }
    }

    @Test("A creation that becomes a standard window is admitted once")
    func unknownCreationPromotedWhenClassified() {
        let (service, _, retry) = pendingDiaFixture()
        var reads = 0
        var created: [CGWindowID] = []
        service.onWindowCreated = { created += $0.liveWindows.map(\.windowID) }
        service.handleWindowCreated(resolvingMetadata: {
            reads += 1
            return reads < 3 ? Self.unknownDiaSurface : AXWindowCreationMetadata(
                windowID: 82_256,
                ownerPID: 69_928,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isModal: false
            )
        })
        retry.runAll()
        var refreshed: [CGWindowID] = []
        service.onDesktopsChanged = { refreshed = $0.liveWindows.map(\.windowID) }
        service.refreshDesktopAssignments()

        #expect(created == [82_256])
        #expect(Set(refreshed) == [82_256, 7])
    }

    @Test("A listed standard window waits for its desktop assignment")
    func standardWindowCreationRetriesUntilDesktopIsReady() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(116_040, ownerPID: 22_502)]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.spaceSwitcher = spaces
        service.armingOverride = { _, _ in .armed }
        service.windowCreationRetryScheduler = retry.schedule
        var snapshots: [RuntimeWindowSnapshot] = []
        service.onWindowCreated = { snapshots.append($0) }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 116_040,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        #expect(snapshots.isEmpty)

        spaces.windowDesktops = [116_040: 0]
        retry.runNext()
        reporter.flush()

        #expect(snapshots.count == 1)
        let attempts = recentDiagnosticEvents(in: directory).filter {
            $0["event"] == "window_creation_detection_attempted"
        }
        #expect(attempts.map { $0["result"] } == ["desktop_unresolved", "detected"])
    }

    @Test("A non-modal dialog requests attention and remains eligible for discovery")
    func nonModalDialogCreationEntersStandardDiscovery() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(700, ownerPID: 10)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var attention: [(CGWindowID, pid_t)] = []
        var createdSnapshots = 0
        service.onSystemAttentionRequested = { attention.append(($0, $1)) }
        service.onWindowCreated = { _ in createdSnapshots += 1 }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 700,
            ownerPID: 10,
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))

        #expect(attention.map(\.0) == [700])
        #expect(attention.map(\.1) == [10])
        #expect(createdSnapshots == 1)
    }

    @Test("A non-modal dialog retries discovery without repeating system attention")
    func nonModalDialogCreationRetriesUntilListed() {
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.windowCreationRetryScheduler = retry.schedule
        var attention: [(CGWindowID, pid_t)] = []
        var createdSnapshots = 0
        service.onSystemAttentionRequested = { attention.append(($0, $1)) }
        service.onWindowCreated = { _ in createdSnapshots += 1 }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 700,
            ownerPID: 10,
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))
        #expect(attention.count == 1)
        #expect(createdSnapshots == 0)

        windowService.windowList = [liveWindow(700, ownerPID: 10)]
        retry.runNext()

        #expect(attention.count == 1)
        #expect(createdSnapshots == 1)
    }

    @Test("A system dialog requests attention without entering window discovery")
    func systemDialogCreationDoesNotEnterStandardDiscovery() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(700, ownerPID: 10)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var attention: [(CGWindowID, pid_t)] = []
        var createdSnapshots = 0
        service.onSystemAttentionRequested = { attention.append(($0, $1)) }
        service.onWindowCreated = { _ in createdSnapshots += 1 }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 700,
            ownerPID: 10,
            role: kAXWindowRole as String,
            subrole: kAXSystemDialogSubrole as String,
            isModal: false
        ))

        #expect(attention.map(\.0) == [700])
        #expect(attention.map(\.1) == [10])
        #expect(createdSnapshots == 0)
    }

    @Test("Debut's own windows stay on their explicit discovery path")
    func ownWindowCreationDoesNotEnterGenericDiscovery() {
        let windowService = MockWindowService()
        windowService.windowList = [WindowInfo(
            windowID: 701,
            ownerBundleID: "com.thomplth.Debut",
            ownerName: "Debut",
            ownerPID: 10,
            title: "Debut Tutorial",
            bounds: .zero,
            isOnScreen: true
        )]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var createdSnapshots = 0
        service.onWindowCreated = { _ in createdSnapshots += 1 }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 701,
            ownerPID: 10,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))

        #expect(createdSnapshots == 0)
        #expect(service.diagnosticTrackingSnapshot.knownWindowIDs.isEmpty)
    }

    @Test("A full scan reports a window that no earlier event detected")
    func laterFullScanReportsMissedWindowDetection() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
            AppInfo(bundleID: "com.openai.codex", name: "Codex", pid: 20, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(1, ownerPID: 10),
            liveWindow(2, ownerPID: 20),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 2 },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 2, pid: 20)

        service.handleAppActivation(
            AppInfo(bundleID: "com.openai.codex", name: "Codex", pid: 20, isHidden: false)
        )
        reporter.flush()

        let event = try #require(durableDiagnosticEvents(in: directory).first {
            $0["event"] == "window_detection_late" && $0["windowID"] == "1"
        })
        #expect(event["trigger"] == "app_activation")
        #expect(event["bundleID"] == "notion.id")
        #expect(event["creationNotificationSeen"] == "false")
        #expect(event["lifecycleObserverPresent"] == "false")
    }

    @Test("A later scan reports why creation detection exhausted its retries")
    func laterFullScanCarriesCreationFailure() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let retry = DeferredWindowCreationRetryScheduler()
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 22_502, isHidden: false),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 116_040 },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.armingOverride = { _, _ in .armed }
        service.windowCreationRetryScheduler = retry.schedule

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 116_040,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        retry.runAll()

        windowService.windowList = [liveWindow(116_040, ownerPID: 22_502)]
        service.handleAppActivation(
            AppInfo(
                bundleID: "company.thebrowser.dia",
                name: "Dia",
                pid: 22_502,
                isHidden: false
            )
        )
        reporter.flush()

        let event = try #require(durableDiagnosticEvents(in: directory).first {
            $0["event"] == "window_detection_late" && $0["windowID"] == "116040"
        })
        #expect(event["creationNotificationSeen"] == "true")
        #expect(event["creationFailureReason"] == "window_not_listed")
        #expect(event["creationAttempts"] == "5")
    }

    @Test("A promptly detected creation is not reported as late by the next full scan")
    func promptCreationIsNotReportedLate() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 22_502, isHidden: false),
        ]
        windowService.windowList = [liveWindow(116_040, ownerPID: 22_502)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 116_040 },
            frontmostPIDProvider: { 22_502 },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.armingOverride = { _, _ in .armed }

        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 116_040,
            ownerPID: 22_502,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        service.handleAppActivation(
            AppInfo(
                bundleID: "company.thebrowser.dia",
                name: "Dia",
                pid: 22_502,
                isHidden: false
            )
        )
        reporter.flush()

        #expect(!durableDiagnosticEvents(in: directory).contains {
            $0["event"] == "window_detection_late" && $0["windowID"] == "116040"
        })
    }

    @Test("A delayed AX focus probe does not hold app activation")
    func delayedFocusProbeDoesNotHoldActivation() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1)]
        let probe = DeferredFocusProbe()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        var callbackOrder: [String] = []
        service.onFrontmostAppChanged = { _, _ in callbackOrder.append("app") }
        service.onAppActivated = { _ in callbackOrder.append("snapshot") }
        service.onWindowActivated = { _, _ in callbackOrder.append("focus") }

        service.handleAppActivation(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)
        )

        #expect(callbackOrder == ["app"])

        probe.resolve(pid: 10, windowID: 1)

        #expect(callbackOrder == ["app", "snapshot", "focus"])
    }

    // KHA-999. The activation snapshot reads every app's Accessibility window list; on the main
    // queue a slow app froze Debut for seconds per switch.
    @Test("App activation reads no window list until its snapshot capture runs")
    func activationSnapshotIsCapturedOffTheCallingTurn() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1)]
        let probe = DeferredFocusProbe()
        let capture = DeferredActivationSnapshotCapture()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            activationSnapshotScheduler: capture.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        var callbackOrder: [String] = []
        service.onAppActivated = { _ in callbackOrder.append("snapshot") }
        service.onWindowActivated = { windowID, _ in callbackOrder.append("focus \(windowID)") }

        service.handleAppActivation(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)
        )
        probe.resolve(pid: 10, windowID: 1)

        #expect(windowService.listWindowsCount == 0)
        #expect(callbackOrder.isEmpty)

        capture.runFirst()

        #expect(windowService.listWindowsCount == 1)
        #expect(callbackOrder == ["snapshot", "focus 1"])
    }

    @Test("A snapshot captured for a superseded activation is not published")
    func supersededActivationSnapshotIsDropped() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "app.a", name: "A", pid: 10, isHidden: false),
            AppInfo(bundleID: "app.b", name: "B", pid: 20, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1, ownerPID: 10), liveWindow(2, ownerPID: 20)]
        let probe = DeferredFocusProbe()
        let capture = DeferredActivationSnapshotCapture()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            activationSnapshotScheduler: capture.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        var focusedWindowIDs: [CGWindowID?] = []
        service.onAppActivated = { focusedWindowIDs.append($0.focusedWindowID) }

        service.handleAppActivation(AppInfo(bundleID: "app.a", name: "A", pid: 10, isHidden: false))
        probe.resolve(pid: 10, windowID: 1)
        service.handleAppActivation(AppInfo(bundleID: "app.b", name: "B", pid: 20, isHidden: false))
        probe.resolve(pid: 20, windowID: 2)
        capture.runFirst()
        capture.runFirst()

        #expect(focusedWindowIDs == [2])
    }

    // KHA-1043. A new window's AX element and the window list were read on the main queue; while
    // Xcode relaunched one creation held Debut for 2.5s.
    @Test("Window creation reads Accessibility and the window list only off the calling turn")
    func creationDetectionReadsOffTheCallingTurn() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(5, ownerPID: 10)]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        spaces.windowDesktops = [5: 0]
        let reads = DeferredDiscoveryRead()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            discoveryReadScheduler: reads.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        service.armingOverride = { _, _ in .armed }
        var metadataReads = 0
        var created: [CGWindowID] = []
        service.onWindowCreated = { created += $0.liveWindows.map(\.windowID) }

        service.handleWindowCreated(resolvingMetadata: {
            metadataReads += 1
            return AXWindowCreationMetadata(
                windowID: 5,
                ownerPID: 10,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isModal: false
            )
        })

        #expect(metadataReads == 0)
        #expect(windowService.scopedListRequests.isEmpty)
        #expect(created.isEmpty)

        reads.runAll()

        // KHA-1045: only the new window's owner is asked, never every app.
        #expect(metadataReads == 1)
        #expect(windowService.listWindowsCount == 0)
        #expect(windowService.scopedListRequests == [[10]])
        #expect(created == [5])
    }

    @Test("Launch discovery reads the window list only off the calling turn")
    func launchDiscoveryReadsOffTheCallingTurn() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(3, ownerPID: 30)]
        let reads = DeferredDiscoveryRead()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 3 },
            discoveryReadScheduler: reads.schedule,
            frontmostPIDProvider: { 30 },
            launchDiscoveryDelay: 0,
            processExitMonitor: MockProcessExitMonitor()
        )
        var discovered: [CGWindowID] = []
        service.onWindowsDiscovered = { discovered = $0.map(\.windowID) }

        service.handleAppLaunch(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false)
        )

        #expect(windowService.scopedListRequests.isEmpty)
        #expect(discovered.isEmpty)

        reads.runAll()

        #expect(windowService.listWindowsCount == 0)
        #expect(windowService.scopedListRequests == [[30]])
        #expect(discovered == [3])
    }

    @Test("Without an AX answer, a launched app's window in front on screen is credited over listing order")
    func launchFallbackPrefersOnScreenFrontWindow() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(3, ownerPID: 30), liveWindow(4, ownerPID: 30)]
        windowService.visibleFrontWindowID = 4
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            frontmostPIDProvider: { 30 },
            launchDiscoveryDelay: 0,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .armed }
        var activated: [(CGWindowID, WindowActivationEvidence)] = []
        service.onWindowActivated = { activated.append(($0, $1)) }

        service.handleAppLaunch(
            AppInfo(bundleID: "com.thomplth.debut.e2e.stalled-focus", name: "Stalled", pid: 30, isHidden: false)
        )

        #expect(activated.map(\.0) == [4])
        #expect(activated.map(\.1) == [.observed])
    }

    @Test("Destroy focus recovery reads the window list only off the calling turn")
    func destroyFocusRecoveryReadsOffTheCallingTurn() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7), liveWindow(8)]
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
        ]
        let reads = DeferredDiscoveryRead()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 8 },
            discoveryReadScheduler: reads.schedule,
            frontmostPIDProvider: { 10 },
            processExitMonitor: MockProcessExitMonitor()
        )
        let destroyedElement = AXUIElementCreateApplication(70)
        let survivingElement = AXUIElementCreateApplication(80)
        service.windowElementOverride = { windowID, _ in
            windowID == 7 ? destroyedElement : survivingElement
        }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.registerTracking(windowID: 8, pid: 10)
        var activatedWindowIDs: [CGWindowID] = []
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }

        service.handleWindowDestroyed(element: destroyedElement)

        #expect(windowService.scopedListRequests.isEmpty)
        #expect(activatedWindowIDs.isEmpty)

        reads.runAll()

        #expect(windowService.listWindowsCount == 0)
        #expect(windowService.scopedListRequests == [[10]])
        #expect(activatedWindowIDs == [8])
    }

    @Test("App activation diagnostics bracket the focused-window probe")
    func appActivationDiagnosticsBracketFocusProbe() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 22_502, isHidden: false),
        ]
        windowService.windowList = [liveWindow(104_661, ownerPID: 22_502)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 104_663 },
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )

        service.handleAppActivation(
            AppInfo(
                bundleID: "company.thebrowser.dia",
                name: "Dia",
                pid: 22_502,
                isHidden: false
            )
        )
        reporter.flush()

        let events = durableDiagnosticEvents(in: directory)
        let observed = try #require(events.first { $0["event"] == "app_activation_observed" })
        let probed = try #require(events.first { $0["event"] == "app_activation_focus_probed" })
        #expect(observed["source"] == "workspace_activation")
        #expect(observed["ownerPID"] == "22502")
        #expect(probed["sampledWindowID"] == "104663")
        #expect(probed["resolvedWindowID"] == "104661")
        #expect(probed["elapsedMilliseconds"].flatMap(Double.init) != nil)
        #expect(
            observed["uptimeNanoseconds"].flatMap(UInt64.init)
                .flatMap { start in
                    probed["uptimeNanoseconds"].flatMap(UInt64.init).map { $0 >= start }
                } == true
        )
    }

    @Test("A superseded AX focus probe cannot publish stale activation")
    func supersededFocusProbeCannotPublishActivation() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "app.a", name: "A", pid: 10, isHidden: false),
            AppInfo(bundleID: "app.b", name: "B", pid: 20, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1, ownerPID: 10), liveWindow(2, ownerPID: 20)]
        let probe = DeferredFocusProbe()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        var activatedPIDs: [pid_t] = []
        var focusedWindowIDs: [CGWindowID] = []
        service.onAppActivated = { snapshot in
            if let focusedWindowID = snapshot.focusedWindowID,
               let window = snapshot.liveWindows.first(where: { $0.windowID == focusedWindowID }) {
                activatedPIDs.append(window.ownerPID)
            }
        }
        service.onWindowActivated = { windowID, _ in focusedWindowIDs.append(windowID) }

        service.handleAppActivation(AppInfo(bundleID: "app.a", name: "A", pid: 10, isHidden: false))
        service.handleAppActivation(AppInfo(bundleID: "app.b", name: "B", pid: 20, isHidden: false))
        probe.resolve(pid: 20, windowID: 2)
        probe.resolve(pid: 10, windowID: 1)

        #expect(activatedPIDs == [20])
        #expect(focusedWindowIDs == [2])
    }

    /// KHA-829. Activating an app whose window is fullscreen fires its focus-changed
    /// notification while the activation's own probe is still out, and while that Space animates
    /// in AX names no focused window at all. Starting that second probe silenced the activation's
    /// answer; the second then answered nothing, so the fullscreen window never reached the MRU.
    @Test("A focus-change probe that answers nothing does not silence the activation's answer")
    func emptyFocusChangeProbeKeepsActivationAnswer() {
        for focusChangeAnswersFirst in [false, true] {
            let windowService = MockWindowService()
            windowService.apps = [
                AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false),
            ]
            windowService.windowList = [liveWindow(81_083, ownerPID: 10)]
            let probe = DeferredFocusProbe()
            let service = WindowDiscoveryService(
                windowService: windowService,
                focusProbeScheduler: probe.schedule,
                processExitMonitor: MockProcessExitMonitor()
            )
            service.focusObserverRegistrationOverride = { _ in .success }
            var focusedWindowIDs: [CGWindowID] = []
            service.onWindowActivated = { windowID, _ in focusedWindowIDs.append(windowID) }

            service.installFocusObserver(for: 10, bundleID: "company.thebrowser.dia")
            service.handleAppActivation(
                AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false)
            )
            service.handleFocusChanged()
            if focusChangeAnswersFirst {
                probe.resolveLast(pid: 10, windowID: nil)
                probe.resolve(pid: 10, windowID: nil)
            } else {
                probe.resolve(pid: 10, windowID: nil)
                probe.resolve(pid: 10, windowID: nil)
            }

            #expect(focusedWindowIDs == [81_083], "focus change answered first: \(focusChangeAnswersFirst)")
        }
    }

    /// The reason a focus change supersedes the activation at all: its answer is fresher.
    @Test("A focus-change probe that names a window still supersedes the activation's answer")
    func answeringFocusChangeProbeSupersedesActivation() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1, ownerPID: 10), liveWindow(2, ownerPID: 10)]
        let probe = DeferredFocusProbe()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.focusObserverRegistrationOverride = { _ in .success }
        var focusedWindowIDs: [CGWindowID] = []
        service.onWindowActivated = { windowID, _ in focusedWindowIDs.append(windowID) }

        service.installFocusObserver(for: 10, bundleID: "company.thebrowser.dia")
        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false)
        )
        service.handleFocusChanged()
        probe.resolveLast(pid: 10, windowID: 2)
        probe.resolve(pid: 10, windowID: 1)

        #expect(focusedWindowIDs == [2])
    }

    @Test("Cross-process AX focus reads use a short timeout")
    func focusProbeTimeoutIsBounded() {
        #expect(WindowDiscoveryService.focusProbeTimeout > 0)
        #expect(WindowDiscoveryService.focusProbeTimeout <= 0.1)
    }

    // A switcher is never the app the user switched to. As an accessory app Debut was filtered
    // out of the activation notification by its policy alone; as a regular app it arrives like
    // any other, and answering would name Debut the frontmost app and reconcile every window
    // each time its own Settings window or overlay took focus.
    @Test("Debut's own activation is not an app activation")
    func ownActivationIsIgnored() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.thomplth.Debut", name: "Debut", pid: 10, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 1 },
            processExitMonitor: MockProcessExitMonitor()
        )
        var callbackOrder: [String] = []
        service.onFrontmostAppChanged = { bundleID, _ in
            callbackOrder.append("app:\(bundleID ?? "nil")")
        }
        service.onWindowActivated = { _, _ in callbackOrder.append("focus") }
        service.onAppActivated = { _ in callbackOrder.append("snapshot") }

        service.handleAppActivation(
            AppInfo(bundleID: "com.thomplth.Debut", name: "Debut", pid: 10, isHidden: false)
        )

        #expect(callbackOrder.isEmpty)
    }

    // The reconciler decides space membership from the snapshot alone, so a snapshot that
    // omits desktops silently reverts it to guessing from the active space.
    @Test("Activation snapshots carry the desktop macOS reports for each window")
    func activationSnapshotCarriesDesktops() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 0)
        spaces.windowDesktops = [1: 0, 2: 2]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 1 },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        var desktopIndexes: [CGWindowID: Int] = [:]
        service.onAppActivated = { desktopIndexes = $0.desktopIndexes }

        service.handleAppActivation(AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false))

        #expect(desktopIndexes == [1: 0, 2: 2])
    }

    // Dragging a window to another desktop activates no app, so the activation snapshot never
    // fires and the assignment stayed stale until the user clicked the window — the move was
    // invisible in Debut until then. A desktop change has to take its own snapshot.
    @Test("A desktop refresh snapshots where every window now is")
    func desktopRefreshSnapshotsDesktops() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        windowService.allWindowIDList = [1, 2]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 0)
        spaces.windowDesktops = [1: 0, 2: 2]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        var snapshot: RuntimeWindowSnapshot?
        service.onDesktopsChanged = { snapshot = $0 }

        service.refreshDesktopAssignments()

        #expect(snapshot?.desktopIndexes == [1: 0, 2: 2])
        #expect(snapshot?.liveWindows.map(\.windowID) == [1, 2])
        // Nothing was activated, so naming a focused window would reorder a space on a
        // refresh that is only meant to answer "where is everything now".
        #expect(snapshot?.focusedWindowID == nil)
    }

    @Test("A background desktop refresh publishes the same complete snapshot")
    func backgroundDesktopRefreshSnapshotsDesktops() async {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        windowService.allWindowIDList = [1, 2]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 0)
        spaces.windowDesktops = [1: 0, 2: 2]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces

        await confirmation("desktop snapshot published") { published in
            await withCheckedContinuation { continuation in
                service.onDesktopsChanged = { snapshot in
                    #expect(snapshot.desktopIndexes == [1: 0, 2: 2])
                    #expect(snapshot.liveWindows.map(\.windowID) == [1, 2])
                    #expect(snapshot.focusedWindowID == nil)
                    published()
                    continuation.resume()
                }
                service.refreshDesktopAssignmentsInBackground()
            }
        }
    }

    // A window can only be contradicted while its own desktop is showing, and the desktop
    // change that reveals it runs this refresh — not a full reconcile. Leaving the verdict
    // out of the snapshot means nothing ever evicts a ghost that was already assigned.
    @Test("A desktop refresh carries the AX contradictions it just observed")
    func desktopRefreshCarriesAXContradictions() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1)]
        windowService.allWindowIDList = [1, 2]
        windowService.axContradictedWindowIDList = [2]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var snapshot: RuntimeWindowSnapshot?
        service.onDesktopsChanged = { snapshot = $0 }

        service.refreshDesktopAssignments()

        #expect(snapshot?.axContradictedWindowIDs == [2])
    }

    @Test("Startup reconcile places each window on the desktop it is actually on")
    func startupReconcilePlacesByDesktop() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        windowService.allWindowIDList = [1, 2]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 0)
        spaces.windowDesktops = [1: 2, 2: 1]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.spaceSwitcher = spaces
        var manager = SpaceManager()
        manager.reconcileSpaceStacks(with: .synthetic(desktopCount: 3))

        service.reconcileWindows(&manager)

        #expect(manager.spaceContainingWindow(windowID: 1) == manager.spaces[2].id)
        #expect(manager.spaceContainingWindow(windowID: 2) == manager.spaces[1].id)
        reporter.flush()
        let summary = try #require(durableDiagnosticEvents(in: directory).first {
            $0["event"] == "windows_reconciled"
        })
        #expect(summary["windowIDsBySpace"] == ";2;1")
    }

    // The first-run path bypasses the reconciler entirely, so it needs the desktop rule
    // spelled out separately or a fresh install collapses every desktop onto space 1.
    @Test("First-run population places windows by desktop rather than all on space 1")
    func defaultSpacePopulationPlacesByDesktop() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        spaces.windowDesktops = [1: 1, 2: 0]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        var manager = SpaceManager()
        manager.reconcileSpaceStacks(with: .synthetic(desktopCount: 2))

        service.populateInitialWindows(&manager)

        #expect(manager.spaceContainingWindow(windowID: 1) == manager.spaces[1].id)
        #expect(manager.spaceContainingWindow(windowID: 2) == manager.spaces[0].id)
    }

    // KHA-782: stage 1 was the fallback for a window whose desktop has no single answer, left
    // over from the virtual-stage model. The desktop macOS reports as showing is the answer.
    @Test("A window with no single desktop answer lands on the showing desktop, not the first")
    func unresolvedWindowLandsOnShowingDesktop() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        windowService.allWindowIDList = [1, 2]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 2)
        spaces.windowDesktops = [2: 1]
        spaces.allDesktopWindowIDs = [1]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        var manager = SpaceManager()
        manager.reconcileSpaceStacks(with: .synthetic(desktopCount: 3))
        manager.activateSpace(id: manager.spaces[2].id)

        service.reconcileWindows(&manager)

        #expect(manager.spaceContainingWindow(windowID: 1) == manager.spaces[2].id)
        #expect(manager.spaceContainingWindow(windowID: 2) == manager.spaces[1].id)
    }

    @Test("First-run population puts an unresolved window on the showing desktop")
    func firstRunUnresolvedWindowLandsOnShowingDesktop() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1)]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 2)
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.spaceSwitcher = spaces
        var manager = SpaceManager()
        manager.reconcileSpaceStacks(with: .synthetic(desktopCount: 3))
        manager.activateSpace(id: manager.spaces[2].id)

        service.populateInitialWindows(&manager)

        #expect(manager.spaceContainingWindow(windowID: 1) == manager.spaces[2].id)
    }

    @Test("Launch publishes its complete window batch before focused-window activation")
    func knownLaunchedWindowStillActivates() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(3, ownerPID: 30)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 3 },
            frontmostPIDProvider: { 30 },
            launchDiscoveryDelay: 0,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.registerTracking(windowID: 3, pid: 30)

        var availableWindowIDs: [CGWindowID] = []
        var activatedWindowIDs: [CGWindowID] = []
        var callbackOrder: [String] = []
        service.onWindowsDiscovered = {
            callbackOrder.append("windows")
            availableWindowIDs = $0.map(\.windowID)
        }
        service.onWindowActivated = { windowID, _ in
            callbackOrder.append("focus")
            activatedWindowIDs.append(windowID)
        }

        service.handleAppLaunch(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false)
        )

        #expect(availableWindowIDs == [3])
        #expect(activatedWindowIDs == [3])
        #expect(callbackOrder == ["windows", "focus"])
    }

    @Test("Activation falls back to the activated app's frontmost enumerated window")
    func activationFallsBackToEnumeratedWindow() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(3, ownerPID: 30),
            liveWindow(4, ownerPID: 30),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        var activatedWindowIDs: [CGWindowID] = []
        var snapshotFocusedWindowID: CGWindowID?
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }
        service.onAppActivated = { snapshotFocusedWindowID = $0.focusedWindowID }

        service.handleAppActivation(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false)
        )

        #expect(activatedWindowIDs == [3])
        #expect(snapshotFocusedWindowID == 3)
    }

    @Test("Activation replaces a stale focused window with the frontmost live window")
    func activationReplacesStaleFocusedWindow() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false),
        ]
        windowService.windowList = [
            liveWindow(3, ownerPID: 30),
            liveWindow(4, ownerPID: 30),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 99 },
            processExitMonitor: MockProcessExitMonitor()
        )
        var activatedWindowIDs: [CGWindowID] = []
        var snapshotFocusedWindowID: CGWindowID?
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }
        service.onAppActivated = { snapshotFocusedWindowID = $0.focusedWindowID }

        service.handleAppActivation(
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 30, isHidden: false)
        )

        #expect(activatedWindowIDs == [3])
        #expect(snapshotFocusedWindowID == 3)
    }

    @Test("Empty window snapshot does not erase state while apps are running")
    func emptySnapshotWithRunningApps() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.a", name: "A", pid: 10, isHidden: false),
        ]

        var spaceManager = SpaceManager()
        spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "Saved", ownerPID: 10),
            toSpaceID: spaceManager.activeSpaceID
        )

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID) == [101])
    }

    // Plausibility used to gate admission only, so a window admitted while it looked like a
    // window stayed assigned forever once it stopped being one. Dia window 4797 degraded into
    // an 84x77 layer-3 surface and sat in space 3 for hours, blank, because CGWindowList still
    // listed it, its process was alive, and no AX destroy notification ever arrived — every
    // eviction path Debut had.
    @Test("Reconciliation parks an assigned window that has degraded into a non-window")
    func reconciliationParksDisqualifiedLiveWindows() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 40694, isHidden: false),
        ]
        windowService.windowList = [WindowInfo(
            windowID: 4794,
            ownerBundleID: "company.thebrowser.dia",
            ownerName: "Dia",
            ownerPID: 40694,
            title: "Leisure",
            bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
            isOnScreen: true
        )]
        windowService.disqualifiedWindowIDList = [4797]

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(4794), CGWindowID(4797)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "company.thebrowser.dia",
                    ownerName: "Dia",
                    windowTitle: "",
                    ownerPID: 40694
                ),
                toSpaceID: spaceID
            )
        }

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID) == [4794])
        // Dormant, not deleted — the same recoverability the untrackable path preserves.
        #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [4797])
    }

    @Test("An assigned window whose frame collapsed stays switchable; a new small one is refused")
    func reconciliationKeepsAssignedWindowWithCollapsedFrame() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 1990, isHidden: false)]
        windowService.windowList = [liveWindow(365, ownerPID: 1990)]
        windowService.allWindowIDList = [365, 366, 900]
        windowService.undersizedWindowIDList = [366, 900]

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(365), CGWindowID(366)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "notion.id",
                    ownerName: "Notion",
                    windowTitle: "",
                    ownerPID: 1990
                ),
                toSpaceID: spaceID
            )
        }

        let discovery = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        for _ in 0..<2 {
            discovery.reconcileWindows(&spaceManager)
            #expect(spaceManager.activeSpace.windows.map(\.windowID) == [365, 366])
            #expect(spaceManager.dormantWindowAssignments.isEmpty)
        }
        #expect(spaceManager.spaceContainingWindow(windowID: 900) == nil)
    }

    // The other three eviction paths can all miss a dismissed sheet indefinitely: it keeps a
    // layer-0 surface on a resolved desktop for the life of its app, so nothing degrades, no
    // destroy notification arrives, and the AX verdict waits on the user visiting that desktop.
    // Measured 2026-09-04: System Settings showed four cards for one window, and Dia's dismissed
    // 424x200 popup 62652 was still assigned hours later.
    @Test("Reconciliation parks a live window the window server parents to another")
    func reconciliationParksParentedLiveWindows() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 40694, isHidden: false),
        ]
        windowService.windowList = [WindowInfo(
            windowID: 62650,
            ownerBundleID: "company.thebrowser.dia",
            ownerName: "Dia",
            ownerPID: 40694,
            title: "Leisure",
            bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
            isOnScreen: true
        )]
        windowService.parentedWindowIDList = [62652]

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(62650), CGWindowID(62652)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "company.thebrowser.dia",
                    ownerName: "Dia",
                    windowTitle: "",
                    ownerPID: 40694
                ),
                toSpaceID: spaceID
            )
        }

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID) == [62650])
        // An app that models a genuinely independent window as a child would land here too, so
        // this must stay recoverable on the next snapshot rather than deleting the assignment.
        #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [62652])
    }

    // Parking a window while still offering it as live undoes itself: the dormant assignment the
    // park just created is an exact windowID+PID+bundle match, which is the strongest recovery
    // there is, so the reconciler restores it on the same pass. Observed live — CrossOver window
    // 44254 was parked `disqualified` at 2026-09-02T14:16:55Z and parked again at 14:23:06Z,
    // which it could only be after being let back in.
    //
    // The case above misses this because its fixture never offers the parented window as live,
    // so it proves the park and not the refusal. This one does both, and repeats the pass to
    // show the window stays parked rather than oscillating.
    @Test("A parked window is refused from the same snapshot that parked it",
          arguments: [ParkVerdict.parented, ParkVerdict.disqualified, ParkVerdict.orderedOut])
    func reconciliationRefusesTheWindowsItParks(verdict: ParkVerdict) {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 40694, isHidden: false),
        ]
        windowService.windowList = [CGWindowID(62650), CGWindowID(62652)].map { windowID in
            WindowInfo(
                windowID: windowID,
                ownerBundleID: "company.thebrowser.dia",
                ownerName: "Dia",
                ownerPID: 40694,
                title: windowID == 62650 ? "Leisure" : "",
                bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
                isOnScreen: true
            )
        }
        switch verdict {
        case .parented: windowService.parentedWindowIDList = [62652]
        case .disqualified: windowService.disqualifiedWindowIDList = [62652]
        case .orderedOut: windowService.orderedOutWindowIDList = [62652]
        }

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(62650), CGWindowID(62652)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "company.thebrowser.dia",
                    ownerName: "Dia",
                    windowTitle: "",
                    ownerPID: 40694
                ),
                toSpaceID: spaceID
            )
        }

        let discovery = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        for _ in 0..<2 {
            discovery.reconcileWindows(&spaceManager)
            #expect(spaceManager.activeSpace.windows.map(\.windowID) == [62650])
            #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [62652])
        }
    }

    // A window admitted while its desktop was hidden can only be contradicted once that
    // desktop shows, so refusing it at admission never reaches the ones already assigned.
    @Test("Reconciliation parks a live window AX contradicts on its own showing desktop")
    func reconciliationParksAXContradictedLiveWindows() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.google.Chrome", name: "Chrome", pid: 89895, isHidden: false),
        ]
        windowService.windowList = [WindowInfo(
            windowID: 17774,
            ownerBundleID: "com.google.Chrome",
            ownerName: "Chrome",
            ownerPID: 89895,
            title: "Inbox",
            bounds: CGRect(x: 0, y: 0, width: 2131, height: 1440),
            isOnScreen: true
        )]
        windowService.axContradictedWindowIDList = [17776]

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(17774), CGWindowID(17776)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "com.google.Chrome",
                    ownerName: "Chrome",
                    windowTitle: "",
                    ownerPID: 89895
                ),
                toSpaceID: spaceID
            )
        }

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID) == [17774])
        #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [17776])
    }

    @Test("Reconciliation reads every Accessibility-derived answer inside one shared sweep")
    func reconciliationSharesOneAccessibilitySweep() {
        let windowService = MockWindowService()
        var spaceManager = SpaceManager()

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(windowService.sharedSweepCount == 1)
        #expect(windowService.sweepReadsOutsideSharedPass.isEmpty)
    }

    // The counterpart guard. A window can drop out of `listWindows()` for reasons that say
    // nothing about it — macOS reports no single desktop for an all-Spaces or fullscreen
    // window — and parking on that would strand real windows every time one goes fullscreen.
    @Test("An unadmitted window that was never disqualified stays assigned")
    func reconciliationKeepsUnadmittedButUndisqualifiedWindows() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.apple.finder", name: "Finder", pid: 673, isHidden: false),
        ]
        windowService.windowList = [WindowInfo(
            windowID: 64,
            ownerBundleID: "com.apple.finder",
            ownerName: "Finder",
            ownerPID: 673,
            title: "Developer",
            bounds: CGRect(x: 0, y: 0, width: 1276, height: 738),
            isOnScreen: true
        )]
        windowService.disqualifiedWindowIDList = []

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        for windowID in [CGWindowID(64), CGWindowID(8208)] {
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "com.apple.finder",
                    ownerName: "Finder",
                    windowTitle: "Developer",
                    ownerPID: 673
                ),
                toSpaceID: spaceID
            )
        }

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID).contains(8208))
        #expect(spaceManager.dormantWindowAssignments.isEmpty)
    }

    @Test("Startup reconciliation makes explicitly untrackable AX windows dormant")
    func startupMakesUntrackableWindowsDormant() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.google.Chrome", name: "Chrome", pid: 10, isHidden: false),
        ]
        windowService.windowList = [WindowInfo(
            windowID: 1,
            ownerBundleID: "com.google.Chrome",
            ownerName: "Chrome",
            ownerPID: 10,
            title: "Tab",
            bounds: .zero,
            isOnScreen: true
        )]
        windowService.untrackableWindowIDList = [99]

        var spaceManager = SpaceManager()
        let spaceID = spaceManager.activeSpaceID
        spaceManager.addWindow(
            SpaceWindow(windowID: 1, ownerBundleID: "com.google.Chrome", ownerName: "Chrome", windowTitle: "Tab", ownerPID: 10),
            toSpaceID: spaceID
        )
        spaceManager.addWindow(
            SpaceWindow(windowID: 99, ownerBundleID: "com.google.Chrome", ownerName: "Chrome", windowTitle: "Recent Download History", ownerPID: 10),
            toSpaceID: spaceID
        )

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.map(\.windowID) == [1])
        // A misreported classification must stay recoverable. Deleting the
        // assignment discards the only record of where the window belonged.
        #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [99])
        #expect(spaceManager.dormantWindowAssignments.first?.spaceID == spaceID)
    }

    @Test("A window misreported as untrackable returns to its own space, not the active one")
    func untrackableWindowReturnsToItsOriginalSpace() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false),
        ]
        windowService.untrackableWindowIDList = [22357]

        var spaceManager = SpaceManager()
        spaceManager.addFixtureDesktop()
        spaceManager.addFixtureDesktop()
        let originalSpaceID = spaceManager.spaces[2].id
        spaceManager.addWindow(
            SpaceWindow(windowID: 22357, ownerBundleID: "company.thebrowser.dia", ownerName: "Dia", windowTitle: "Leisure", ownerPID: 10),
            toSpaceID: originalSpaceID
        )

        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.reconcileWindows(&spaceManager)
        #expect(spaceManager.dormantWindowAssignments.count == 1)

        // The classification recovers, and the browser has retitled the window
        // in the meantime — the case that defeats exact-title matching.
        windowService.untrackableWindowIDList = []
        windowService.windowList = [WindowInfo(
            windowID: 22357,
            ownerBundleID: "company.thebrowser.dia",
            ownerName: "Dia",
            ownerPID: 10,
            title: "Develop: something else",
            bounds: .zero,
            isOnScreen: true
        )]
        service.reconcileWindows(&spaceManager)

        #expect(spaceManager.dormantWindowAssignments.isEmpty)
        #expect(spaceManager.spaces[0].windows.isEmpty)
        #expect(spaceManager.spaces[2].windows.map(\.windowID) == [22357])
    }

    // Exclusion is a snapshot filter everywhere else, which refuses admission but cannot reach
    // an assignment that is already live: the window is absent from every later snapshot, so no
    // reconcile, desktop refresh, or activation can move or remove it. Evicting only at launch
    // and on a settings change left a Finder window admitted through the activation path live
    // for the rest of the session, unmovable and unremovable.
    @Test("Reconcile evicts live and dormant assignments for excluded apps")
    func reconcileEvictsExcludedAssignments() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutDiscoveryDiag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
            AppInfo(bundleID: "com.apple.finder", name: "Finder", pid: 20, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1)]

        var spaceManager = SpaceManager()
        spaceManager.addFixtureDesktop()
        spaceManager.addWindow(
            SpaceWindow(windowID: 1, ownerBundleID: "notion.id", ownerName: "Notion", windowTitle: "Window 1", ownerPID: 10),
            toSpaceID: spaceManager.spaces[0].id
        )
        spaceManager.addWindow(
            SpaceWindow(windowID: 40915, ownerBundleID: "com.apple.finder", ownerName: "Finder", windowTitle: "Debut", ownerPID: 20),
            toSpaceID: spaceManager.spaces[1].id
        )
        spaceManager.addWindow(
            SpaceWindow(windowID: 40916, ownerBundleID: "com.apple.finder", ownerName: "Finder", windowTitle: "Downloads", ownerPID: 20),
            toSpaceID: spaceManager.spaces[1].id
        )
        _ = spaceManager.makeWindowDormant(windowID: 40916)

        let redactor = DiagnosticRedactor(salt: "salt-a")
        let reporter = DiagnosticReporter(directory: directory, redactor: redactor)
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        service.excludedBundleIDs = ["com.apple.finder"]
        service.reconcileWindows(&spaceManager)
        reporter.flush()

        #expect(spaceManager.allSpaces.flatMap(\.windows).map(\.windowID) == [1])
        #expect(spaceManager.dormantWindowAssignments.isEmpty)

        let lines = try String(contentsOf: directory.appendingPathComponent("diagnostic.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
        let evictions = lines.filter { $0["event"] == "window_evicted" }
        #expect(evictions.map { $0["windowID"] } == ["40915", "40916"])
        #expect(evictions.allSatisfy { $0["reason"] == "excluded" })
        #expect(evictions.first?["bundleID"] == "com.apple.finder")
        #expect(evictions.first?["windowTitleHash"] == redactor.hashedTitle("Debut"))
        #expect(evictions.first?["fromSpace"] == "1")
    }

    @Test("Untrackable dormancy is reported with the placement it set aside")
    func untrackableDormancyIsReported() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutDiscoveryDiag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 10, isHidden: false),
        ]
        windowService.untrackableWindowIDList = [22357]

        var spaceManager = SpaceManager()
        spaceManager.addFixtureDesktop()
        spaceManager.addWindow(
            SpaceWindow(windowID: 22357, ownerBundleID: "company.thebrowser.dia", ownerName: "Dia", windowTitle: "Leisure", ownerPID: 10),
            toSpaceID: spaceManager.spaces[1].id
        )

        let redactor = DiagnosticRedactor(salt: "salt-a")
        let reporter = DiagnosticReporter(directory: directory, redactor: redactor)
        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        ).reconcileWindows(&spaceManager)
        reporter.flush()

        let lines = try String(contentsOf: directory.appendingPathComponent("diagnostic.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
        let dormancy = try #require(lines.first { $0["event"] == "window_made_dormant" })
        #expect(dormancy["reason"] == "untrackable")
        #expect(dormancy["windowID"] == "22357")
        #expect(dormancy["bundleID"] == "company.thebrowser.dia")
        #expect(dormancy["windowTitleHash"] == redactor.hashedTitle("Leisure"))
        #expect(dormancy["fromSpace"] == "1")

        let summary = try #require(lines.first { $0["event"] == "windows_reconciled" })
        #expect(summary["parked"] == "1")
    }

    // `liveCount` counts the snapshot, not what reconciliation acted on, so once a verdict can
    // hold a window out of the reconciler the two diverge and nothing records by how much. The
    // refusal is the whole fix and it is invisible in the log without this — which is how the
    // park/re-admit loop it replaces stayed legible only as a window parked twice.
    @Test("The summary reports how many live windows a verdict refused")
    func refusedWindowsAreCounted() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutDiscoveryDiag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 40694, isHidden: false),
        ]
        windowService.windowList = [CGWindowID(62650), CGWindowID(62652)].map { windowID in
            WindowInfo(
                windowID: windowID,
                ownerBundleID: "company.thebrowser.dia",
                ownerName: "Dia",
                ownerPID: 40694,
                title: "Leisure",
                bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
                isOnScreen: true
            )
        }
        windowService.parentedWindowIDList = [62652]

        var spaceManager = SpaceManager()
        let reporter = DiagnosticReporter(directory: directory, redactor: DiagnosticRedactor(salt: "salt-a"))
        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        ).reconcileWindows(&spaceManager)
        reporter.flush()

        let lines = try String(contentsOf: directory.appendingPathComponent("diagnostic.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
        let summary = try #require(lines.first { $0["event"] == "windows_reconciled" })
        #expect(summary["liveCount"] == "2")
        #expect(summary["refused"] == "1")
    }

    @Test("Empty window snapshot makes stopped-app assignments dormant")
    func emptySnapshotMakesStoppedWindowsDormant() {
        let windowService = MockWindowService()
        var spaceManager = SpaceManager()
        spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "Saved", ownerPID: 10),
            toSpaceID: spaceManager.activeSpaceID
        )

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.activeSpace.windows.isEmpty)
        #expect(spaceManager.dormantWindowAssignments.map(\.window.windowID) == [101])
    }

    @Test("Startup reconciliation restores a dormant window after relaunch")
    func startupRestoresDormantWindowAfterRelaunch() {
        let windowService = MockWindowService()
        var spaceManager = SpaceManager()
        let originalSpaceID = spaceManager.activeSpaceID
        spaceManager.addFixtureDesktop()
        spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "Saved", ownerPID: 10),
            toSpaceID: originalSpaceID
        )
        _ = spaceManager.makeWindowsDormant(forOwnerPID: 10)
        windowService.apps = [AppInfo(bundleID: "com.a", name: "A", pid: 20, isHidden: false)]
        windowService.windowList = [WindowInfo(
            windowID: 201,
            ownerBundleID: "com.a",
            ownerName: "A",
            ownerPID: 20,
            title: "Saved",
            bounds: .zero,
            isOnScreen: true
        )]
        windowService.allWindowIDList = [201]

        WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        ).reconcileWindows(&spaceManager)

        #expect(spaceManager.dormantWindowAssignments.isEmpty)
        #expect(spaceManager.spaceContainingWindow(windowID: 201) == originalSpaceID)
    }

    @Test("Startup partial snapshot preserves omitted windows and their spaces")
    func startupPartialSnapshotPreservesAssignments() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
        ]
        windowService.windowList = [liveWindow(1)]

        var spaceManager = SpaceManager()
        let space1 = spaceManager.spaces[0].id
        spaceManager.addFixtureDesktop()
        let space2 = spaceManager.spaces[1].id
        spaceManager.addWindow(
            SpaceWindow(windowID: 1, ownerBundleID: "notion.id", ownerName: "Notion", windowTitle: "Window 1", ownerPID: 10),
            toSpaceID: space1
        )
        spaceManager.addWindow(
            SpaceWindow(windowID: 2, ownerBundleID: "notion.id", ownerName: "Notion", windowTitle: "Window 2", ownerPID: 10),
            toSpaceID: space2
        )

        let discovery = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        discovery.reconcileWindows(&spaceManager)

        #expect(spaceManager.spaceContainingWindow(windowID: 1) == space1)
        #expect(spaceManager.spaceContainingWindow(windowID: 2) == space2)

        windowService.windowList = [liveWindow(1), liveWindow(2)]
        discovery.reconcileWindows(&spaceManager)

        #expect(spaceManager.spaceContainingWindow(windowID: 1) == space1)
        #expect(spaceManager.spaceContainingWindow(windowID: 2) == space2)
    }

    @Test("Tracking a window also monitors its process even when AX registration fails")
    func trackingStartsProcessExitMonitoring() {
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: processExitMonitor
        )

        service.registerTracking(windowID: 101, pid: 10)

        #expect(processExitMonitor.monitoredPIDs == [10])
    }

    @Test("Direct and workspace exit signals share idempotent cleanup")
    func duplicateProcessExitSignalsAreIdempotent() {
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: processExitMonitor
        )
        var terminatedPIDs: [pid_t] = []
        service.onAppTerminated = { terminatedPIDs.append($0) }
        service.registerTracking(windowID: 101, pid: 10)

        processExitMonitor.emitExit(pid: 10)
        service.handleProcessExit(pid: 10)

        #expect(terminatedPIDs == [10])
        #expect(!processExitMonitor.monitoredPIDs.contains(10))
    }

    @Test("Observer pruning does not discard process exit monitoring")
    func observerPruningKeepsProcessExitMonitoring() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.b", name: "B", pid: 20, isHidden: false),
        ]
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: processExitMonitor
        )
        service.registerTracking(windowID: 101, pid: 10)

        service.handleAppActivation(
            AppInfo(bundleID: "com.b", name: "B", pid: 20, isHidden: false)
        )

        #expect(processExitMonitor.monitoredPIDs.contains(10))
    }

    @Test("A hidden tracked app remains live until its process exits")
    func hiddenAppDoesNotTriggerTermination() {
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "com.a", name: "A", pid: 10, isHidden: true),
        ]
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: processExitMonitor
        )
        var terminatedPIDs: [pid_t] = []
        service.onAppTerminated = { terminatedPIDs.append($0) }
        service.registerTracking(windowID: 101, pid: 10)

        service.handleAppActivation(
            AppInfo(bundleID: "com.a", name: "A", pid: 10, isHidden: true)
        )

        #expect(terminatedPIDs.isEmpty)
        #expect(processExitMonitor.monitoredPIDs.contains(10))
    }

    @Test("Rapid same-bundle relaunch makes the old window dormant and restores the new one")
    func rapidSameBundleRelaunchRestoresDormantAssignment() {
        let oldPID: pid_t = 10
        let newPID: pid_t = 20
        let windowService = MockWindowService()
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            frontmostPIDProvider: { nil },
            launchDiscoveryDelay: 0,
            processExitMonitor: processExitMonitor
        )
        var spaceManager = SpaceManager()
        let originalSpaceID = spaceManager.activeSpaceID
        spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Document",
                ownerPID: oldPID
            ),
            toSpaceID: originalSpaceID
        )
        service.onAppTerminated = { pid in
            _ = spaceManager.makeWindowsDormant(forOwnerPID: pid)
        }
        service.onWindowsDiscovered = { windows in
            var reconciler = RuntimeWindowReconciler()
            _ = reconciler.reconcile(
                RuntimeWindowSnapshot(liveWindows: windows, allWindowIDs: nil),
                spaceManager: &spaceManager
            )
        }
        service.registerTracking(windowID: 101, pid: oldPID)

        processExitMonitor.emitExit(pid: oldPID)
        windowService.windowList = [WindowInfo(
            windowID: 201,
            ownerBundleID: "com.a",
            ownerName: "A",
            ownerPID: newPID,
            title: "Document",
            bounds: .zero,
            isOnScreen: true
        )]
        service.handleAppLaunch(
            AppInfo(bundleID: "com.a", name: "A", pid: newPID, isHidden: false)
        )

        #expect(spaceManager.dormantWindowAssignments.isEmpty)
        #expect(spaceManager.spaceContainingWindow(windowID: 201) == originalSpaceID)
        #expect(spaceManager.spaces.flatMap(\.windows).map(\.windowID) == [201])
        #expect(processExitMonitor.monitoredPIDs == [newPID])
    }

    // Dia's updater activates its replacement process before that process publishes any
    // windows. The first activation scan therefore returns empty. Creation observation must
    // already be armed at the application level, or the eventual windows remain invisible
    // until some unrelated activation triggers a full scan.
    @Test("A relaunched app arms creation observation before its windows exist")
    func relaunchedAppArmsCreationObservationBeforeWindowsExist() {
        let newPID: pid_t = 20
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: newPID, isHidden: false),
        ]
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: processExitMonitor
        )
        var observedPIDs: [pid_t] = []
        service.windowCreationObserverRegistrationOverride = { pid in
            observedPIDs.append(pid)
            return .success
        }

        service.handleAppActivation(
            AppInfo(
                bundleID: "company.thebrowser.dia",
                name: "Dia",
                pid: newPID,
                isHidden: false
            )
        )

        #expect(observedPIDs == [newPID])
        #expect(processExitMonitor.monitoredPIDs == [newPID])
    }

    @Test("Creation observation retries a freshly launched app's transient AX refusal")
    func creationObservationRetriesTransientAXRefusal() {
        let retry = ImmediateRetryScheduler()
        let windowService = MockWindowService()
        windowService.apps = [
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 20, isHidden: false),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.windowCreationObserverRegistrationOverride = { _ in
            attempts += 1
            return attempts == 1 ? .cannotComplete : .success
        }
        service.windowCreationObserverRetryScheduler = {
            retry.schedule(after: $0, work: $1)
        }

        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 20, isHidden: false)
        )

        #expect(attempts == 2)
        #expect(retry.delays == [0.25])
    }

    @Test("An app that hangs through its launch has the window it opened meanwhile found once it answers")
    func windowOpenedWhileLaunchHungIsFound() {
        let retry = DeferredWindowCreationRetryScheduler()
        let app = AppInfo(bundleID: "com.slow", name: "Slow", pid: 20, isHidden: false)
        let windowService = MockWindowService()
        windowService.apps = [app]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            launchDiscoveryDelay: 0,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .armed }
        var isAnswering = false
        service.windowCreationObserverRegistrationOverride = { _ in
            isAnswering ? .success : .cannotComplete
        }
        service.windowCreationObserverRetryScheduler = {
            retry.schedule(delay: $0, work: $1)
        }
        var discovered: [CGWindowID] = []
        service.onWindowsDiscovered = { discovered += $0.map(\.windowID) }

        service.handleAppLaunch(app)
        #expect(discovered.isEmpty)
        isAnswering = true
        windowService.windowList = [liveWindow(7, ownerPID: 20)]
        retry.runAll()

        #expect(discovered == [7])
    }

    @Test("Launch and activation share one creation-observer retry chain")
    func launchAndActivationShareCreationObserverRetryChain() {
        let retry = DeferredWindowCreationRetryScheduler()
        let app = AppInfo(
            bundleID: "company.thebrowser.dia",
            name: "Dia",
            pid: 20,
            isHidden: false
        )
        let windowService = MockWindowService()
        windowService.apps = [app]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            launchDiscoveryDelay: 0,
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.windowCreationObserverRegistrationOverride = { _ in
            attempts += 1
            return .cannotComplete
        }
        service.windowCreationObserverRetryScheduler = {
            retry.schedule(delay: $0, work: $1)
        }

        service.handleAppLaunch(app)
        service.handleAppActivation(app)

        #expect(attempts == 1)
        #expect(retry.delays == [0.25])
    }

    @Test("Process exit cancels a pending creation-observer retry")
    func processExitCancelsCreationObserverRetry() {
        let retry = DeferredWindowCreationRetryScheduler()
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.windowCreationObserverRegistrationOverride = { _ in
            attempts += 1
            return .cannotComplete
        }
        service.windowCreationObserverRetryScheduler = {
            retry.schedule(delay: $0, work: $1)
        }

        service.handleAppActivation(
            AppInfo(bundleID: "company.thebrowser.dia", name: "Dia", pid: 20, isHidden: false)
        )
        service.handleProcessExit(pid: 20)
        retry.runAll()

        #expect(attempts == 1)
    }

    @Test("A window ID reused by a different process is re-armed rather than skipped as already tracked")
    func reusedWindowIDForNewProcessIsRearmed() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts: [(CGWindowID, pid_t)] = []
        service.armingOverride = { windowID, pid in
            attempts.append((windowID, pid))
            return .armed
        }

        service.registerTracking(windowID: 101, pid: 10)
        // The old process's exit was never signaled, so bookkeeping still points at pid 10
        // when a new process reuses windowID 101.
        service.registerTracking(windowID: 101, pid: 20)

        #expect(attempts.map(\.1) == [10, 20])
        #expect(service.diagnosticTrackingSnapshot.windowOwners.first { $0.windowID == 101 }?.ownerPID == 20)
    }

    @Test("Launch discovery re-tracks a window ID that was already known under a different process")
    func launchDiscoveryRetracksReusedWindowIDForNewProcess() {
        let windowService = MockWindowService()
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            frontmostPIDProvider: { nil },
            launchDiscoveryDelay: 0,
            processExitMonitor: processExitMonitor
        )
        var attempts: [(CGWindowID, pid_t)] = []
        service.armingOverride = { windowID, pid in
            attempts.append((windowID, pid))
            return .armed
        }
        service.registerTracking(windowID: 101, pid: 10)

        // Old process's exit signal never arrives (missed/delayed), so armedWindowIDs and
        // windowOwnerPIDs still point at the old PID when the new process reuses windowID 101.
        windowService.windowList = [WindowInfo(
            windowID: 101,
            ownerBundleID: "com.a",
            ownerName: "A",
            ownerPID: 20,
            title: "Document",
            bounds: .zero,
            isOnScreen: true
        )]
        service.handleAppLaunch(AppInfo(bundleID: "com.a", name: "A", pid: 20, isHidden: false))

        #expect(attempts.map(\.1) == [10, 20])
        #expect(processExitMonitor.monitoredPIDs.contains(20))
    }

    // MARK: - Lifecycle notification arming

    @Test("A window whose notifications were rejected is not treated as tracked")
    func rejectedArmingLeavesWindowUnarmed() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .notificationRejected(-25204) }

        service.registerTracking(windowID: 1, pid: 10)

        #expect(service.unarmedWindowIDs == [1])
        #expect(service.armedWindowIDs.isEmpty)
    }

    @Test("Arming is retried after a rejection instead of being blocked forever")
    func armingIsRetriedAfterRejection() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.armingOverride = { _, _ in
            attempts += 1
            return attempts == 1 ? .notificationRejected(-25204) : .armed
        }

        service.registerTracking(windowID: 1, pid: 10)
        service.registerTracking(windowID: 1, pid: 10)

        #expect(attempts == 2)
        #expect(service.armedWindowIDs == [1])
        #expect(service.unarmedWindowIDs.isEmpty)
    }

    @Test("Lifecycle notifications observe the application rather than a recyclable window element")
    func lifecycleNotificationsUseApplicationScope() {
        let pid: pid_t = 42
        let target = WindowDiscoveryService.lifecycleNotificationTarget(for: pid)

        #expect(CFEqual(target, AXUIElementCreateApplication(pid)))
        #expect(!CFEqual(target, AXUIElementCreateSystemWide()))
    }

    @Test("An armed window is not re-armed on every activation")
    func armedWindowIsNotRearmed() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.windowElementOverride = { _, _ in AXUIElementCreateSystemWide() }
        service.armingOverride = { _, _ in
            attempts += 1
            return .armed
        }

        service.registerTracking(windowID: 1, pid: 10)
        service.registerTracking(windowID: 1, pid: 10)
        service.registerTracking(windowID: 1, pid: 10)

        #expect(attempts == 1)
    }

    @Test("An armed window with no element yet re-attempts the lookup on the next activation")
    func armedWindowWithoutElementRetriesElementLookup() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        var elementAvailable = false
        service.windowElementOverride = { _, _ in elementAvailable ? element : nil }
        service.armingOverride = { _, _ in .armed }

        service.registerTracking(windowID: 7, pid: 10)
        #expect(service.trackedWindowElement(windowID: 7) == nil)

        elementAvailable = true
        service.registerTracking(windowID: 7, pid: 10)

        #expect(service.trackedWindowElement(windowID: 7) != nil)
    }

    @Test("Reset clears tracking caches and allows live windows to be armed again")
    func resetWindowTracking() {
        let processExitMonitor = MockProcessExitMonitor()
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: processExitMonitor
        )
        var attempts = 0
        service.armingOverride = { _, _ in
            attempts += 1
            return .armed
        }
        service.registerTracking(windowID: 1, pid: 10)

        service.resetWindowTracking()

        #expect(service.diagnosticTrackingSnapshot.knownWindowIDs.isEmpty)
        #expect(service.diagnosticTrackingSnapshot.armedWindowIDs.isEmpty)
        #expect(service.diagnosticTrackingSnapshot.windowOwners.isEmpty)
        #expect(processExitMonitor.monitoredPIDs.isEmpty)

        service.registerTracking(windowID: 1, pid: 10)
        #expect(attempts == 2)
        #expect(service.armedWindowIDs == [1])
    }

    @Test("A window that fails to arm is recorded as unarmed, not silently dropped")
    func failedArmingIsRecordedUnarmed() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { _, _ in .observerUnavailable }

        service.registerTracking(windowID: 7, pid: 10)

        #expect(service.unarmedWindowIDs == [7])
    }

    @Test("Repeated arming failures never exclude a window from discovery")
    func repeatedArmingFailureKeepsWindowDiscoverable() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [AppInfo(bundleID: "com.a", name: "A", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var attempts = 0
        service.armingOverride = { _, _ in
            attempts += 1
            return .observerUnavailable
        }

        var spaceManager = SpaceManager()
        for _ in 0..<4 { service.reconcileWindows(&spaceManager) }

        // Retrying forever is the point: only a destroy notification may retire a window.
        #expect(attempts == 4)
        #expect(service.retiredWindowIDs.isEmpty)
        #expect(service.discoverRunningWindows().map(\.windowID) == [7])
    }

    @Test("A destroyed window is not re-admitted while its process still lists it")
    func destroyedWindowIsNotReadmitted() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)

        service.handleWindowDestroyed(element: element)

        // A dismissed panel can stay in CGWindowList for the life of its process, so the
        // window is still listed here and only the destroy notification proves it is gone.
        #expect(service.discoverRunningWindows().isEmpty)
    }

    @Test("A new creation event revives a retired window ID in the same process")
    func creationEventRevivesRetiredWindowIdentity() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)

        // The window-server surface is not proof of a new lifetime.
        #expect(service.discoverRunningWindows().isEmpty)
        #expect(service.retiredWindowIDs == [7])

        var snapshots: [RuntimeWindowSnapshot] = []
        service.onWindowCreated = { snapshots.append($0) }
        service.handleWindowCreated(AXWindowCreationMetadata(
            windowID: 7,
            ownerPID: 10,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        reporter.flush()

        #expect(snapshots.first?.liveWindows.map(\.windowID) == [7])
        #expect(service.retiredWindowIDs.isEmpty)
        #expect(service.diagnosticTrackingSnapshot.knownWindowIDs == [7])
        let revival = try #require(durableDiagnosticEvents(in: directory).first {
            $0["event"] == "window_retirement_cleared"
        })
        #expect(revival["reason"] == "creation_event")
        #expect(revival["ownerPID"] == "10")
        #expect(revival["windowID"] == "7")
    }

    @Test("Destroying a frontmost app window transfers focus to its surviving window")
    func destroyedWindowTransfersFocusToSurvivor() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7), liveWindow(8)]
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
        ]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 8 },
            frontmostPIDProvider: { 10 },
            processExitMonitor: MockProcessExitMonitor()
        )
        let destroyedElement = AXUIElementCreateApplication(70)
        let survivingElement = AXUIElementCreateApplication(80)
        service.windowElementOverride = { windowID, _ in
            windowID == 7 ? destroyedElement : survivingElement
        }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.registerTracking(windowID: 8, pid: 10)
        var activatedWindowIDs: [CGWindowID] = []
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }

        service.handleWindowDestroyed(element: destroyedElement)

        #expect(activatedWindowIDs == [8])
        #expect(service.retiredWindowIDs == [7])
    }

    @Test("Destroy focus recovery is discarded after another app takes focus")
    func destroyedWindowFocusRecoveryRequiresSameFrontmostApp() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7), liveWindow(8)]
        windowService.apps = [
            AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
        ]
        let probe = DeferredFocusProbe()
        let frontmostPID = FrontmostPIDBox(10)
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusProbeScheduler: probe.schedule,
            frontmostPIDProvider: frontmostPID.read,
            processExitMonitor: MockProcessExitMonitor()
        )
        let destroyedElement = AXUIElementCreateApplication(70)
        service.windowElementOverride = { _, _ in destroyedElement }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        var activatedWindowIDs: [CGWindowID] = []
        service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }

        service.handleWindowDestroyed(element: destroyedElement)
        frontmostPID.write(20)
        probe.resolve(pid: 10, windowID: 8)

        #expect(activatedWindowIDs.isEmpty)
    }

    @Test("Destroy focus recovery rejects the retired or an unknown window")
    func destroyedWindowFocusRecoveryRequiresLiveSurvivor() {
        func recoveredWindow(for focusedWindowID: CGWindowID?) -> [CGWindowID] {
            let windowService = MockWindowService()
            windowService.windowList = [liveWindow(7), liveWindow(8)]
            windowService.apps = [
                AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false),
            ]
            let service = WindowDiscoveryService(
                windowService: windowService,
                focusedWindowProvider: { _ in focusedWindowID },
                frontmostPIDProvider: { 10 },
                processExitMonitor: MockProcessExitMonitor()
            )
            let destroyedElement = AXUIElementCreateApplication(70)
            service.windowElementOverride = { _, _ in destroyedElement }
            service.armingOverride = { _, _ in .armed }
            service.registerTracking(windowID: 7, pid: 10)
            var activatedWindowIDs: [CGWindowID] = []
            service.onWindowActivated = { windowID, _ in activatedWindowIDs.append(windowID) }

            service.handleWindowDestroyed(element: destroyedElement)

            return activatedWindowIDs
        }

        #expect(recoveredWindow(for: nil).isEmpty)
        #expect(recoveredWindow(for: 7).isEmpty)
        #expect(recoveredWindow(for: 9).isEmpty)
    }

    @Test("A window ID recycled by another process is admitted again")
    func recycledWindowIDIsAdmittedForNewOwner() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)

        windowService.windowList = [liveWindow(7, ownerPID: 20)]

        #expect(service.discoverRunningWindows().map(\.windowID) == [7])
    }

    @Test("A resized window reports the size it was resized to")
    func resizeReportsTheNewSize() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.windowSizeReader = { _ in CGSize(width: 900, height: 600) }
        var reported: [CGWindowID: CGSize] = [:]
        service.onWindowResized = { reported[$0] = $1 }
        service.registerTracking(windowID: 7, pid: 10)

        service.handleWindowResized(element: element)

        #expect(reported == [7: CGSize(width: 900, height: 600)])
    }

    @Test("A resize Accessibility cannot measure reports nothing")
    func unreadableResizeReportsNothing() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.windowSizeReader = { _ in nil }
        var reported = false
        service.onWindowResized = { _, _ in reported = true }
        service.registerTracking(windowID: 7, pid: 10)

        service.handleWindowResized(element: element)
        // An untracked element resolves to no window, which is the same silence.
        service.windowSizeReader = { _ in CGSize(width: 900, height: 600) }
        service.handleWindowResized(element: AXUIElementCreateApplication(10))

        #expect(!reported)
    }

    @Test("Process exit drops that app's retired window records")
    func processExitClearsRetiredWindows() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)
        #expect(service.retiredWindowIDs == [7])

        service.handleProcessExit(pid: 10)

        #expect(service.retiredWindowIDs.isEmpty)
    }

    @Test("A destroyed window stays retired across a relaunch")
    func retirementSurvivesRelaunch() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)

        #expect(service.retiredWindowRecords == [
            RetiredWindowRecord(windowID: 7, ownerPID: 10, ownerBundleID: "notion.id")
        ])

        // The next launch sees the same still-running process still listing the dead surface.
        let relaunched = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        relaunched.restoreRetiredWindows(
            service.retiredWindowRecords,
            runningBundleIDsByPID: [10: "notion.id"]
        )

        #expect(relaunched.discoverRunningWindows().isEmpty)
    }

    // The verdict has to reach disk on its own schedule, not the app's. Assignments are written
    // continuously by the debounced saver, so a verdict written only at termination is lost to
    // every kill — including the `pkill` in this repo's own install loop — while the assignment
    // it overrules survives, and the next startup reconcile re-admits the dead surface.
    @Test("A tombstone is published the moment it is recorded")
    func retirementIsPublishedWhenRecorded() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        var published: [[RetiredWindowRecord]] = []
        service.onRetiredWindowsChanged = { published.append($0) }

        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)

        #expect(published.last == [
            RetiredWindowRecord(windowID: 7, ownerPID: 10, ownerBundleID: "notion.id")
        ])
    }

    @Test("Dropping a tombstone is published too")
    func retirementPurgeIsPublished() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)

        var published: [[RetiredWindowRecord]] = []
        service.onRetiredWindowsChanged = { published.append($0) }
        service.handleProcessExit(pid: 10)

        // A stale tombstone left on disk would refuse a future window of a reissued PID.
        #expect(published.last == [])
    }

    @Test("A restored retirement is ignored when its PID now runs a different app")
    func restoredRetirementIgnoredForReissuedPID() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.restoreRetiredWindows(
            [RetiredWindowRecord(windowID: 7, ownerPID: 10, ownerBundleID: "com.other")],
            runningBundleIDsByPID: [10: "notion.id"]
        )

        #expect(service.discoverRunningWindows().map(\.windowID) == [7])
    }

    @Test("A restored retirement evicts the assignment the state file brought back")
    func restoredRetirementEvictsPersistedAssignment() {
        let windowService = MockWindowService()
        windowService.windowList = [liveWindow(7)]
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            processExitMonitor: MockProcessExitMonitor()
        )
        service.restoreRetiredWindows(
            [RetiredWindowRecord(windowID: 7, ownerPID: 10, ownerBundleID: "notion.id")],
            runningBundleIDsByPID: [10: "notion.id"]
        )

        var spaceManager = SpaceManager()
        spaceManager.addWindow(
            SpaceWindow(
                windowID: 7,
                ownerBundleID: "notion.id",
                ownerName: "Notion",
                windowTitle: "Window 7",
                ownerPID: 10
            ),
            toSpaceID: spaceManager.spaces[0].id
        )

        service.reconcileWindows(&spaceManager)

        #expect(spaceManager.allSpaces.flatMap(\.windowIDs).isEmpty)
        #expect(spaceManager.dormantWindowAssignments.isEmpty)
    }

    @Test("A missing AX element never fails arming, since lifecycle registers on the app")
    func missingAXElementNeverFailsArming() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutArmingTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reporter = DiagnosticReporter(directory: dir)
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor(),
            diagnosticReporter: reporter
        )
        // kAXWindows omits windows on a desktop that is not showing, so a nil element says
        // which desktop is active, not whether the window exists.
        service.windowElementOverride = { _, _ in nil }

        service.registerTracking(windowID: 7, pid: getpid())
        reporter.flush()

        let text = (try? String(
            contentsOf: dir.appendingPathComponent("diagnostic.jsonl"), encoding: .utf8
        )) ?? ""
        #expect(text.contains("element_lookup") == false)
    }

    @Test("Process exit clears both armed and unarmed records for that app")
    func processExitClearsArmingRecords() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { windowID, _ in windowID == 1 ? .armed : .observerUnavailable }
        service.registerTracking(windowID: 1, pid: 10)
        service.registerTracking(windowID: 2, pid: 10)
        service.registerTracking(windowID: 3, pid: 20)

        service.handleProcessExit(pid: 10)

        #expect(service.armedWindowIDs == [])
        #expect(service.unarmedWindowIDs == [3])
    }

    @Test("Unarmed windows reach the reconciler through the activation snapshot")
    func unarmedWindowsSurfaceInSnapshot() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        windowService.windowList = [liveWindow(1), liveWindow(2)]
        windowService.allWindowIDList = [1, 2]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in 1 },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.armingOverride = { windowID, _ in windowID == 2 ? .observerUnavailable : .armed }
        var snapshotUnarmed: Set<CGWindowID> = []
        service.onAppActivated = { snapshotUnarmed = $0.unarmedWindowIDs }

        service.handleAppActivation(AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false))

        #expect(snapshotUnarmed == [2])
    }

    @Test("A tracked window exposes its AX element so raising need not rescan every app")
    func trackedWindowExposesElement() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }

        service.registerTracking(windowID: 101, pid: 10)

        #expect(service.trackedWindowElement(windowID: 101) != nil)
        #expect(service.trackedWindowElement(windowID: 999) == nil)
    }

    @Test("A window that fails to arm exposes no element")
    func unarmedWindowExposesNoElement() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .observerUnavailable }

        service.registerTracking(windowID: 101, pid: 10)

        #expect(service.trackedWindowElement(windowID: 101) == nil)
    }

    @Test("A destroyed window stops exposing its AX element")
    func destroyedWindowDropsElement() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 101, pid: 10)

        service.handleWindowDestroyed(element: element)

        #expect(service.trackedWindowElement(windowID: 101) == nil)
    }

    @Test("Resetting window tracking clears exposed AX elements")
    func resetClearsExposedElements() {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            processExitMonitor: MockProcessExitMonitor()
        )
        let element = AXUIElementCreateSystemWide()
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 101, pid: 10)

        service.resetWindowTracking()

        #expect(service.trackedWindowElement(windowID: 101) == nil)
    }

    // MARK: - Focused-window observer registration

    /// Drives every scheduled retry immediately and records how long each asked to wait.
    private final class ImmediateRetryScheduler {
        private(set) var delays: [TimeInterval] = []

        func schedule(after delay: TimeInterval, work: @escaping () -> Void) {
            delays.append(delay)
            work()
        }
    }

    private func focusObserverService(
        registration: @escaping (pid_t) -> AXError,
        scheduler: ImmediateRetryScheduler? = nil
    ) -> WindowDiscoveryService {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.focusObserverRegistrationOverride = registration
        if let scheduler {
            service.focusObserverRetryScheduler = { scheduler.schedule(after: $0, work: $1) }
        }
        return service
    }

    // `startObserving` had no exclusion check at all, so relaunching Debut while an excluded app
    // was frontmost wired the focused-window observer to it for the whole session: every focus
    // change inside that app then reached the activation path, which admitted its windows. The
    // guard belongs here rather than at the call sites, where only one of the two had it.
    @Test("An excluded app is never given the focused-window observer")
    func excludedAppDoesNotReceiveFocusObserver() {
        var attemptedPIDs: [pid_t] = []
        let service = focusObserverService(registration: { pid in
            attemptedPIDs.append(pid)
            return .success
        })
        service.excludedBundleIDs = ["com.apple.finder"]

        service.installFocusObserver(for: 20, bundleID: "com.apple.finder")

        #expect(attemptedPIDs.isEmpty)
        #expect(service.diagnosticTrackingSnapshot.observedPID == nil)
    }

    // A freshly launched app refuses the registration until its AX server is up — measured at
    // -25204 for nine of nine apps, with the server silent for the first 0.8-2.9s. Debut sees
    // the activation ~0.2s in, so accepting the first answer means never observing focus.
    @Test("A refused focus-observer registration is retried until the app answers")
    func refusedFocusObserverRegistrationIsRetried() {
        let scheduler = ImmediateRetryScheduler()
        var attempts = 0
        let service = focusObserverService(
            registration: { _ in
                attempts += 1
                return attempts < 3 ? .cannotComplete : .success
            },
            scheduler: scheduler
        )

        service.installFocusObserver(for: 10, bundleID: "notion.id")

        #expect(attempts == 3)
        #expect(service.diagnosticTrackingSnapshot.observedPID == 10)
        #expect(scheduler.delays.count == 2)
    }

    // Recording the pid regardless is what made the failure permanent: the `observedPID == pid`
    // early return then refused every later attempt for as long as the app stayed frontmost.
    @Test("A registration that never succeeds is not recorded as observed")
    func failedFocusObserverRegistrationIsNotRecorded() {
        let scheduler = ImmediateRetryScheduler()
        var attempts = 0
        let service = focusObserverService(
            registration: { _ in
                attempts += 1
                return .cannotComplete
            },
            scheduler: scheduler
        )

        service.installFocusObserver(for: 10, bundleID: "notion.id")

        #expect(attempts > 1)
        #expect(service.diagnosticTrackingSnapshot.observedPID == nil)
    }

    // Retries outlive the activation that started them, so one left in flight for an app the
    // user has already left would otherwise claim the observer back from the app they are in.
    @Test("Activating another app abandons a retry still pending for the last one")
    func pendingFocusObserverRetryIsAbandonedOnActivation() {
        var pending: [() -> Void] = []
        var attemptedPIDs: [pid_t] = []
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "notion.id", name: "Notion", pid: 10, isHidden: false)]
        let service = WindowDiscoveryService(
            windowService: windowService,
            focusedWindowProvider: { _ in nil },
            processExitMonitor: MockProcessExitMonitor()
        )
        service.focusObserverRegistrationOverride = { pid in
            attemptedPIDs.append(pid)
            return pid == 10 ? .cannotComplete : .success
        }
        service.focusObserverRetryScheduler = { _, work in pending.append(work) }

        service.installFocusObserver(for: 10, bundleID: "notion.id")
        service.installFocusObserver(for: 20, bundleID: "linear.id")
        for work in pending { work() }

        #expect(service.diagnosticTrackingSnapshot.observedPID == 20)
        #expect(attemptedPIDs == [10, 20])
    }

    // An app that dies before its AX server ever answers would otherwise keep the retry chain
    // running against a dead pid for the rest of the schedule.
    @Test("A process exit abandons the retry still pending for it")
    func processExitAbandonsPendingFocusObserverRetry() {
        var pending: [() -> Void] = []
        var attempts = 0
        let service = focusObserverService(registration: { _ in
            attempts += 1
            return .cannotComplete
        })
        service.focusObserverRetryScheduler = { _, work in pending.append(work) }

        service.installFocusObserver(for: 10, bundleID: "notion.id")
        service.handleProcessExit(pid: 10)
        for work in pending { work() }

        #expect(attempts == 1)
    }

    // The launch pass asks again 0.5s after the activation already did. Restarting the chain
    // would reset the backoff the first one is partway through and double every later attempt.
    @Test("Asking again for an app already being retried does not start a second chain")
    func repeatedInstallDoesNotDuplicateRetryChain() {
        var pending: [() -> Void] = []
        var attempts = 0
        let service = focusObserverService(registration: { _ in
            attempts += 1
            return .cannotComplete
        })
        service.focusObserverRetryScheduler = { _, work in pending.append(work) }

        service.installFocusObserver(for: 10, bundleID: "notion.id")
        service.installFocusObserver(for: 10, bundleID: "notion.id")

        #expect(attempts == 1)
        #expect(pending.count == 1)
    }
}
