import ApplicationServices
import Foundation
import os
import Testing
@testable import DebutCore

/// Stands in for an app that answers Accessibility only once the test lets it, and gives up the
/// way a messaging timeout does if the caller was waiting on it.
private final class UnansweringApp: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var timeouts = 0

    private var answerCount = 0

    var timedOut: Bool { lock.withLock { timeouts > 0 } }
    var answers: Int { lock.withLock { answerCount } }

    func startAnswering() {
        for _ in 0..<16 { gate.signal() }
    }

    func waitForAnswer() -> Bool {
        guard gate.wait(timeout: .now() + 2) == .success else {
            lock.withLock { timeouts += 1 }
            return false
        }
        lock.withLock { answerCount += 1 }
        return true
    }
}

@Suite("Apps that stop answering Accessibility", .serialized)
struct UnansweringAppTests {
    /// A live process other than this one: production monitoring drops an app whose PID has exited.
    private let app = AppInfo(bundleID: "notion.id", name: "Notion", pid: getppid(), isHidden: false)

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func windowService(for app: UnansweringApp) -> AccessibilityWindowService {
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateApplication(self.app.pid)
        service.windowElementResolver = { _ in element }
        service.raiseElement = { _ in app.waitForAnswer() }
        service.pressCloseButton = { _ in app.waitForAnswer() }
        return service
    }

    @MainActor
    private func productionService() -> WindowDiscoveryService {
        let windowService = MockWindowService()
        windowService.apps = [app]
        return WindowDiscoveryService(windowService: windowService)
    }

    @Test("Preparing a window's desktop moves on when its app does not answer in time")
    @MainActor
    func raiseBeforeRevealIsBounded() async {
        let slowApp = UnansweringApp()
        let service = windowService(for: slowApp)

        let raised = service.raiseTrackedWindow(windowID: 7, waitingAtMost: .milliseconds(50))
        slowApp.startAnswering()

        #expect(raised == nil)
        #expect(await waitUntil { slowApp.answers == 1 })
        #expect(!slowApp.timedOut)
    }

    @Test("A window whose app answers is raised before its desktop is shown")
    @MainActor
    func answeredRaisePrecedesReveal() {
        let app = UnansweringApp()
        app.startAnswering()

        let raised = windowService(for: app).raiseTrackedWindow(windowID: 7, waitingAtMost: .seconds(10))

        #expect(raised == true)
    }

    @Test("Closing a window does not wait for its app to answer")
    @MainActor
    func closeDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = windowService(for: slowApp)
        let requested = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        service.closeWindow(windowID: 7) { answer in requested.withLock { $0 = answer } }
        slowApp.startAnswering()

        #expect(await waitUntil { requested.withLock { $0 } == true })
        #expect(!slowApp.timedOut)
    }

    @Test("An app that does not answer a close does not hold up raising another app's window")
    @MainActor
    func unansweredCloseLeavesRaisesFree() async {
        let slowApp = UnansweringApp()
        let service = windowService(for: slowApp)
        service.raiseElement = { _ in true }

        service.closeWindow(windowID: 7) { _ in }
        let raised = service.raiseTrackedWindow(windowID: 8, waitingAtMost: .seconds(1))
        slowApp.startAnswering()

        #expect(raised == true)
        #expect(await waitUntil { slowApp.answers == 1 })
        #expect(!slowApp.timedOut)
    }

    @Test("Tracking a window does not wait for its app to answer")
    @MainActor
    func trackingDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = productionService()
        service.windowElementOverride = { _, _ in nil }
        service.armingOverride = { _, _ in
            slowApp.waitForAnswer() ? .armed : .notificationRejected(AXError.cannotComplete.rawValue)
        }

        service.registerTracking(windowID: 7, pid: app.pid)
        slowApp.startAnswering()

        #expect(await waitUntil { service.armedWindowIDs == [7] })
        #expect(!slowApp.timedOut)
    }

    @Test("Watching a launched app for new windows does not wait for it to answer")
    @MainActor
    func launchDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = productionService()
        service.windowCreationObserverRegistrationOverride = { _ in
            slowApp.waitForAnswer() ? .success : .cannotComplete
        }

        service.handleAppLaunch(app)
        slowApp.startAnswering()

        #expect(await waitUntil { service.isObservingWindowCreation(pid: app.pid) })
        #expect(!slowApp.timedOut)
    }

    @Test("Watching the front app's focus does not wait for it to answer")
    @MainActor
    func focusObservationDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = productionService()
        service.focusObserverRegistrationOverride = { _ in
            slowApp.waitForAnswer() ? .success : .cannotComplete
        }

        service.installFocusObserver(for: app.pid, bundleID: app.bundleID)
        slowApp.startAnswering()

        #expect(await waitUntil { service.diagnosticTrackingSnapshot.observedPID == app.pid })
        #expect(!slowApp.timedOut)
    }

    @Test("A resized window's size is read without waiting for its app")
    @MainActor
    func resizeDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = productionService()
        let element = AXUIElementCreateApplication(app.pid)
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: app.pid)
        #expect(await waitUntil { service.trackedWindowElement(windowID: 7) != nil })
        let size = CGSize(width: 900, height: 600)
        service.windowSizeReader = { _ in slowApp.waitForAnswer() ? size : nil }
        var reported: [CGWindowID: CGSize] = [:]
        service.onWindowResized = { reported[$0] = $1 }

        service.handleWindowResized(element: element)
        slowApp.startAnswering()

        #expect(await waitUntil { reported == [7: size] })
        #expect(!slowApp.timedOut)
    }

    @Test("A renamed window's title is read without waiting for its app")
    @MainActor
    func renameDoesNotWait() async {
        let slowApp = UnansweringApp()
        let service = productionService()
        let element = AXUIElementCreateApplication(app.pid)
        service.windowElementOverride = { _, _ in element }
        service.armingOverride = { _, _ in .armed }
        service.registerTracking(windowID: 7, pid: app.pid)
        #expect(await waitUntil { service.trackedWindowElement(windowID: 7) != nil })
        service.windowTitleReader = { _ in slowApp.waitForAnswer() ? "Renamed" : nil }
        var reported: [CGWindowID: String] = [:]
        service.onWindowTitleChanged = { reported[$0] = $1 }

        service.handleWindowTitleChanged(element: element)
        slowApp.startAnswering()

        #expect(await waitUntil { reported == [7: "Renamed"] })
        #expect(!slowApp.timedOut)
    }
}

@Suite("Window tracking while an app's answer is outstanding")
struct OutstandingArmingTests {
    private let element = AXUIElementCreateApplication(10)

    private func service(
        _ reads: DeferredDiscoveryRead,
        exits: MockProcessExitMonitor = MockProcessExitMonitor()
    ) -> WindowDiscoveryService {
        let service = WindowDiscoveryService(
            windowService: MockWindowService(),
            appReadScheduler: { reads.schedule($0) },
            processExitMonitor: exits
        )
        service.windowElementOverride = { [element] _, _ in element }
        service.armingOverride = { _, _ in .armed }
        return service
    }

    @Test("A window destroyed before its app's answer lands is retired when it does")
    func destructionDuringArmingRetiresTheWindow() {
        let reads = DeferredDiscoveryRead()
        let service = service(reads)
        var closed: [CGWindowID] = []
        service.onWindowClosed = { closed.append($0) }

        service.registerTracking(windowID: 7, pid: 10)
        service.handleWindowDestroyed(element: element)
        reads.runAll()

        #expect(closed == [7])
        #expect(service.armedWindowIDs.isEmpty)
        #expect(service.retiredWindowIDs == [7])
    }

    @Test("An answer landing after its app exited tracks nothing")
    func exitDuringArmingDropsTheAnswer() {
        let reads = DeferredDiscoveryRead()
        let exits = MockProcessExitMonitor()
        let service = service(reads, exits: exits)

        service.registerTracking(windowID: 7, pid: 10)
        exits.emitExit(pid: 10)
        reads.runAll()

        #expect(service.armedWindowIDs.isEmpty)
        #expect(service.trackedWindowElement(windowID: 7) == nil)
    }

    @Test("An answer from before a tracking reset does not count for the window tracked after it")
    func resetDuringArmingDropsTheOldAnswer() {
        let reads = DeferredDiscoveryRead()
        let service = service(reads)
        var outcomes: [WindowArmingOutcome] = [.armed, .observerUnavailable]
        service.armingOverride = { _, _ in outcomes.removeFirst() }

        service.registerTracking(windowID: 7, pid: 10)
        service.resetWindowTracking()
        service.registerTracking(windowID: 7, pid: 10)
        reads.runAll()

        #expect(outcomes.isEmpty)
        #expect(service.armedWindowIDs.isEmpty)
        #expect(service.unarmedWindowIDs == [7])
    }

    @Test("A window already waiting on its app is not registered a second time")
    func repeatedTrackingAsksOnce() {
        let reads = DeferredDiscoveryRead()
        let service = service(reads)
        var arms = 0
        service.armingOverride = { _, _ in
            arms += 1
            return .armed
        }

        service.registerTracking(windowID: 7, pid: 10)
        service.registerTracking(windowID: 7, pid: 10)
        reads.runAll()

        #expect(arms == 1)
        #expect(service.armedWindowIDs == [7])
    }

    @Test("A burst of resizes reads the size once now and once more for everything since")
    func resizeBurstIsCoalesced() {
        let reads = DeferredDiscoveryRead()
        let service = service(reads)
        service.registerTracking(windowID: 7, pid: 10)
        reads.runAll()
        var width: CGFloat = 0
        service.windowSizeReader = { _ in
            width += 100
            return CGSize(width: width, height: 600)
        }
        var reported: [CGFloat] = []
        service.onWindowResized = { reported.append($1.width) }

        for _ in 0..<20 { service.handleWindowResized(element: element) }
        reads.runAll()

        #expect(reported == [100, 200])
    }
}

@Suite("Per-app read queue")
struct PerAppReadQueueTests {
    @Test("Each app is asked one thing at a time while other apps go ahead")
    func readsAreSerialPerApp() {
        let reads = DeferredDiscoveryRead()
        let queue = PerAppReadQueue(schedule: { reads.schedule($0) })
        let log = LockedLog()

        for (pid, name) in [(pid_t(10), "a1"), (10, "a2"), (20, "b1")] {
            queue.enqueue(for: pid) {
                log.append(name)
                return {}
            }
        }

        #expect(reads.pendingCount == 2)
        reads.runAll()
        #expect(log.entries == ["a1", "b1", "a2"])
    }

    @Test("Debut's own windows are read on the calling thread")
    func ownProcessIsReadInPlace() {
        let reads = DeferredDiscoveryRead()
        let queue = PerAppReadQueue(schedule: { reads.schedule($0) })
        let log = LockedLog()

        queue.enqueue(for: getpid()) {
            log.append("read")
            return { log.append("applied") }
        }

        #expect(reads.pendingCount == 0)
        #expect(log.entries == ["read", "applied"])
    }
}

private final class LockedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var entries: [String] { lock.withLock { stored } }

    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
}
